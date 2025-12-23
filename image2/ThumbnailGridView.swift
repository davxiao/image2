//
//  ThumbnailGridView.swift
//  image2
//
//  Created by David Xiao on 12/22/25.
//  https://github.com/davxiao/image2
//
//  A wrapping grid view for displaying image thumbnails with lazy loading,
//  single selection, and keyboard navigation.
//

import SwiftUI
@preconcurrency import AppKit
import Combine

// MARK: - Thumbnail Item Model

/// Represents a single thumbnail item in the grid
struct ThumbnailItem: Identifiable, Hashable {
    let id: UUID
    let url: URL
    let name: String
    
    init(url: URL) {
        self.id = UUID()
        self.url = url
        self.name = url.lastPathComponent
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    
    static func == (lhs: ThumbnailItem, rhs: ThumbnailItem) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Thumbnail Grid Delegate Protocol

/// Protocol for lazy loading of thumbnails
protocol ThumbnailGridDelegate: AnyObject {
    func thumbnailGrid(_ grid: ThumbnailGridNSView, needsImageFor url: URL, at index: Int)
}

// MARK: - Thumbnail Grid View Model

/// View model that manages thumbnail loading and caching
/// Uses TaskCoordinator for priority-based task management
@MainActor
class ThumbnailGridViewModel: ObservableObject {
    @Published var items: [ThumbnailItem] = []
    @Published var selectedIndex: Int? = nil
    @Published var currentDirectory: URL? = nil
    
    // Image cache - Sendable and thread-safe
    let cache: Image2Cache
    private var loadedImages: [URL: NSImage] = [:]
    
    // Placeholder images
    let loadingImage: NSImage
    nonisolated let brokenImage: NSImage
    
    // Supported image extensions - shared with TaskCoordinator
    let supportedExtensions = Set(["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp"])
    
    // Callback for notifying grid view of thumbnail updates
    var onThumbnailLoaded: ((URL, NSImage) -> Void)?
    
    init() {
        // Create cache with reasonable capacity
        cache = Image2Cache(capacity: 500)
        cache.boundingSize = NSSize(width: 160, height: 120)
        cache.fastThumbnails = true
        
        // Create placeholder images
        loadingImage = NSImage(systemSymbolName: "photo", accessibilityDescription: "Loading")
            ?? NSImage(size: NSSize(width: 80, height: 60))
        brokenImage = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Error")
            ?? NSImage(size: NSSize(width: 80, height: 60))
    }
    
    /// Load image files from the specified directory using TaskCoordinator
    /// This cancels all existing preview and thumbnail tasks
    func loadDirectory(_ url: URL) {
        // Clear local state immediately for UI responsiveness
        loadedImages.removeAll()
        currentDirectory = url
        selectedIndex = nil
        items = [] // Clear items immediately
        
        // Capture values needed for the callback
        let supportedExts = self.supportedExtensions
        
        // Use TaskCoordinator for folder enumeration with proper cancellation
        Task {
            await TaskCoordinator.shared.startFolderEnumeration(
                for: url,
                supportedExtensions: supportedExts
            ) { [weak self] imageURLs in
                // Update UI on main actor
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    // Verify we're still looking at the same directory
                    guard self.currentDirectory == url else { return }
                    
                    self.items = imageURLs.map { ThumbnailItem(url: $0) }
                }
            }
        }
    }
    
    /// Request a thumbnail for the given URL and index
    /// Uses TaskCoordinator for background loading with proper priority
    func requestThumbnail(for url: URL, at index: Int) {
        // Check if already loaded
        if loadedImages[url] != nil {
            return
        }
        
        // Check cache first
        if let cachedImage = cache.imageForKeyInvalidatingCacheIfNecessary(url.path) {
            loadedImages[url] = cachedImage
            objectWillChange.send()
            onThumbnailLoaded?(url, cachedImage)
            return
        }
        
        // Capture values needed for background work
        let cache = self.cache
        let brokenImage = self.brokenImage
        
        // Use TaskCoordinator for thumbnail loading
        Task {
            await TaskCoordinator.shared.startThumbnailLoad(
                for: url,
                cache: cache,
                brokenImage: brokenImage
            ) { [weak self] image in
                // Update state on MainActor
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.loadedImages[url] = image
                    self.objectWillChange.send()
                    self.onThumbnailLoaded?(url, image)
                }
            }
        }
    }
    
    /// Get the thumbnail for a URL (returns loading image if not yet loaded)
    func thumbnail(for url: URL) -> NSImage {
        return loadedImages[url] ?? loadingImage
    }
    
    /// Check if a thumbnail is loaded
    func isThumbnailLoaded(for url: URL) -> Bool {
        return loadedImages[url] != nil
    }
    
    /// Select an item at the given index
    func selectIndex(_ index: Int?) {
        guard let index = index, index >= 0, index < items.count else {
            selectedIndex = nil
            return
        }
        selectedIndex = index
    }
    
    /// Navigate selection with keyboard
    func navigateSelection(_ direction: NavigationDirection, columns: Int) {
        guard !items.isEmpty else { return }
        
        let currentIndex = selectedIndex ?? -1
        var newIndex: Int
        
        switch direction {
        case .left:
            newIndex = max(0, currentIndex - 1)
        case .right:
            newIndex = min(items.count - 1, currentIndex + 1)
        case .up:
            newIndex = max(0, currentIndex - columns)
        case .down:
            newIndex = min(items.count - 1, currentIndex + columns)
        case .home:
            newIndex = 0
        case .end:
            newIndex = items.count - 1
        }
        
        if newIndex != currentIndex && newIndex >= 0 {
            selectedIndex = newIndex
        }
    }
    
    enum NavigationDirection {
        case left, right, up, down, home, end
    }
}

// MARK: - Thumbnail Grid NSView

/// Custom NSView that displays thumbnails in a wrapping grid layout
class ThumbnailGridNSView: NSView {
    
    // MARK: - Properties
    
    weak var delegate: ThumbnailGridDelegate?
    
    // Grid configuration
    var cellWidth: CGFloat = 120 {
        didSet { recalculateLayout() }
    }
    var cellHeight: CGFloat = 90 {
        didSet { recalculateLayout() }
    }
    var padding: CGFloat = 16
    var borderPadding: CGFloat = 10  // Padding around the edges of the grid
    var textHeight: CGFloat = 14
    
    // Data
    private(set) var items: [ThumbnailItem] = []
    private var thumbnails: [URL: NSImage] = [:]
    private var requestedURLs: Set<URL> = []
    
    // Selection
    private(set) var selectedIndex: Int? = nil {
        didSet {
            if oldValue != selectedIndex {
                // Redraw old and new selection
                if let old = oldValue {
                    setNeedsDisplay(rectForCell(at: old))
                }
                if let new = selectedIndex {
                    setNeedsDisplay(rectForCell(at: new))
                }
                onSelectionChanged?(selectedIndex)
            }
        }
    }
    var onSelectionChanged: ((Int?) -> Void)?
    
    // Placeholder images
    var loadingImage: NSImage = NSImage(systemSymbolName: "photo", accessibilityDescription: "Loading")
        ?? NSImage(size: NSSize(width: 80, height: 60))
    var brokenImage: NSImage = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Error")
        ?? NSImage(size: NSSize(width: 80, height: 60))
    
    // Layout calculations
    private var numColumns: Int = 1
    private var areaWidth: CGFloat = 0
    private var areaHeight: CGFloat = 0
    private var columnSpacing: CGFloat = 0
    
    // Text cell for drawing filenames
    private let textCell = NSTextFieldCell()
    
    // Scroll view observation
    private var scrollViewObserver: (any NSObjectProtocol)?
    private var boundsObserver: (any NSObjectProtocol)?
    private var windowResizeObserver: (any NSObjectProtocol)?
    
    // MARK: - Initialization
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }
    
    /// Clean up observers when view is removed from window
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cleanupObservers()
        }
        super.viewWillMove(toWindow: newWindow)
    }
    
    private func cleanupObservers() {
        if let observer = scrollViewObserver {
            NotificationCenter.default.removeObserver(observer)
            scrollViewObserver = nil
        }
        if let observer = boundsObserver {
            NotificationCenter.default.removeObserver(observer)
            boundsObserver = nil
        }
        if let observer = windowResizeObserver {
            NotificationCenter.default.removeObserver(observer)
            windowResizeObserver = nil
        }
    }
    
    private func setup() {
        textCell.alignment = .center
        textCell.font = NSFont.systemFont(ofSize: 10)
        textCell.lineBreakMode = .byTruncatingMiddle
    }
    
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        setupScrollViewObserver()
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        setupWindowObserver()
    }
    
    private func setupWindowObserver() {
        // Remove existing window observer
        if let observer = windowResizeObserver {
            NotificationCenter.default.removeObserver(observer)
            windowResizeObserver = nil
        }
        
        // Set up new window observer
        guard let window = window else { return }
        
        windowResizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.handleWindowResize()
        }
    }
    
    private func handleWindowResize() {
        // Defer to next run loop to ensure layout is updated
        DispatchQueue.main.async { [weak self] in
            self?.handleScrollViewResize()
        }
    }
    
    private func setupScrollViewObserver() {
        // Clean up existing observers first
        cleanupObservers()
        
        // Find the enclosing scroll view
        guard let scrollView = enclosingScrollView else { return }
        
        // Enable frame change notifications
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true
        
        // Observe scroll view frame changes
        scrollViewObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.handleScrollViewResize()
            }
        }
        
        // Also observe content view bounds changes (for scrolling/visibility)
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.needsDisplay = true
            }
        }
    }
    
    private func handleScrollViewResize() {
        guard let scrollView = enclosingScrollView else { return }
        
        let contentWidth = scrollView.contentView.bounds.width
        
        // Recalculate layout first (this updates numColumns based on new width)
        let oldNumColumns = numColumns
        
        // Temporarily update bounds width to get proper calculation
        var newFrame = frame
        newFrame.size.width = contentWidth
        frame = newFrame
        
        recalculateLayout()
        
        // Update height based on new layout
        let newHeight = intrinsicContentSize.height
        frame = NSRect(x: 0, y: 0, width: contentWidth, height: max(newHeight, scrollView.contentView.bounds.height))
        
        // Only redraw if layout actually changed
        if oldNumColumns != numColumns || needsDisplay {
            needsDisplay = true
        }
    }
    
    // MARK: - View Configuration
    
    override var isFlipped: Bool { true }
    
    override var acceptsFirstResponder: Bool { true }
    
    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }
    
    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }
    
    // MARK: - Data Management
    
    func setItems(_ newItems: [ThumbnailItem]) {
        items = newItems
        thumbnails.removeAll()
        requestedURLs.removeAll()
        selectedIndex = nil
        recalculateLayout()
        needsDisplay = true
    }
    
    func setThumbnail(_ image: NSImage, for url: URL, at index: Int) {
        thumbnails[url] = image
        requestedURLs.remove(url)
        
        // Verify the item is still at the expected index
        if index < items.count && items[index].url == url {
            setNeedsDisplay(rectForCell(at: index))
        } else {
            // Search for the item
            if let actualIndex = items.firstIndex(where: { $0.url == url }) {
                setNeedsDisplay(rectForCell(at: actualIndex))
            }
        }
    }
    
    func thumbnail(for url: URL) -> NSImage? {
        return thumbnails[url]
    }
    
    // MARK: - Layout
    
    private func recalculateLayout() {
        let viewWidth = bounds.width
        guard viewWidth > 0 else { return }
        
        // Calculate available width after border padding
        let availableWidth = viewWidth - (borderPadding * 2)
        
        // Calculate number of columns
        numColumns = max(1, Int(availableWidth / (cellWidth + padding / 2)))
        columnSpacing = (availableWidth - CGFloat(numColumns) * cellWidth) / CGFloat(numColumns)
        areaWidth = cellWidth + columnSpacing
        areaHeight = cellHeight + padding + textHeight
        
        // Update intrinsic content size for scroll view
        invalidateIntrinsicContentSize()
    }
    
    override var intrinsicContentSize: NSSize {
        guard !items.isEmpty else {
            return NSSize(width: NSView.noIntrinsicMetric, height: 100)
        }
        
        let numRows = (items.count + numColumns - 1) / numColumns
        // Include border padding at top and bottom
        let contentHeight = CGFloat(numRows) * areaHeight + (borderPadding * 2)
        let height = max(contentHeight, superview?.bounds.height ?? 100)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }
    
    override func layout() {
        super.layout()
        recalculateLayout()
    }
    
    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        recalculateLayout()
        needsDisplay = true
    }
    
    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.width
        super.setFrameSize(newSize)
        
        // Recalculate layout if width changed
        if oldWidth != newSize.width {
            recalculateLayout()
            needsDisplay = true
        }
    }
    
    // MARK: - Cell Geometry
    
    private func rectForCell(at index: Int) -> NSRect {
        guard index >= 0 && index < items.count else { return .zero }
        
        let row = index / numColumns
        let col = index % numColumns
        
        return NSRect(
            x: borderPadding + areaWidth * CGFloat(col),
            y: borderPadding + areaHeight * CGFloat(row),
            width: areaWidth,
            height: areaHeight
        )
    }
    
    private func imageRectForCell(at index: Int) -> NSRect {
        guard index >= 0 && index < items.count else { return .zero }
        
        let row = index / numColumns
        let col = index % numColumns
        
        let x = borderPadding + cellWidth * CGFloat(col) + columnSpacing * (CGFloat(col) + 0.5)
        let y = borderPadding + (cellHeight + textHeight) * CGFloat(row) + padding * (CGFloat(row) + 0.5)
        
        return NSRect(x: x, y: y, width: cellWidth, height: cellHeight)
    }
    
    private func indexForPoint(_ point: NSPoint) -> Int? {
        guard !items.isEmpty && areaWidth > 0 && areaHeight > 0 else { return nil }
        
        // Adjust point for border padding
        let adjustedX = point.x - borderPadding
        let adjustedY = point.y - borderPadding
        
        // Check if point is within the grid area (not in border padding)
        guard adjustedX >= 0 && adjustedY >= 0 else { return nil }
        
        let col = min(numColumns - 1, max(0, Int(adjustedX / areaWidth)))
        let row = max(0, Int(adjustedY / areaHeight))
        let index = row * numColumns + col
        
        return index < items.count ? index : nil
    }
    
    // MARK: - Drawing
    
    override func draw(_ dirtyRect: NSRect) {
        // Background
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
        
        guard !items.isEmpty else { return }
        
        let isFirstResponder = window?.firstResponder == self
        
        for (index, item) in items.enumerated() {
            let cellRect = rectForCell(at: index)
            
            // Skip cells outside dirty rect
            guard cellRect.intersects(dirtyRect) else { continue }
            
            // Draw selection background
            if selectedIndex == index {
                let selectionColor = isFirstResponder && window?.isKeyWindow == true
                    ? NSColor.selectedContentBackgroundColor
                    : NSColor.unemphasizedSelectedContentBackgroundColor
                selectionColor.setFill()
                cellRect.fill()
            }
            
            // Get or request thumbnail
            var image: NSImage
            if let cached = thumbnails[item.url] {
                image = cached
            } else {
                image = loadingImage
                // Request thumbnail if not already requested
                if !requestedURLs.contains(item.url) {
                    requestedURLs.insert(item.url)
                    delegate?.thumbnailGrid(self, needsImageFor: item.url, at: index)
                }
            }
            
            // Calculate image rect (centered and scaled)
            let imageRect = imageRectForCell(at: index)
            let scaledRect = scaledCenteredRect(for: image.size, in: imageRect)
            
            // Draw white background for transparent images
            NSColor.white.setFill()
            scaledRect.insetBy(dx: 1, dy: 1).fill()
            
            // Draw image - use drawInRect which respects the flipped coordinate system
            image.draw(in: scaledRect, from: NSRect(origin: .zero, size: image.size), operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            
            // Draw filename
            let textRect = NSRect(
                x: cellRect.origin.x,
                y: cellRect.origin.y + cellHeight + padding / 2,
                width: areaWidth,
                height: textHeight + padding / 2
            )
            textCell.stringValue = item.name
            textCell.textColor = selectedIndex == index ? NSColor.selectedMenuItemTextColor : NSColor.labelColor
            textCell.drawInterior(withFrame: textRect, in: self)
        }
    }
    
    private func scaledCenteredRect(for sourceSize: NSSize, in boundsRect: NSRect) -> NSRect {
        guard sourceSize.width > 0 && sourceSize.height > 0 else {
            return boundsRect
        }
        
        var destRect = NSRect.zero
        
        // Calculate size
        if sourceSize.width <= boundsRect.width && sourceSize.height <= boundsRect.height {
            destRect.size = sourceSize
        } else {
            let wRatio = boundsRect.width / sourceSize.width
            let hRatio = boundsRect.height / sourceSize.height
            
            if wRatio < hRatio {
                destRect.size.width = boundsRect.width
                destRect.size.height = sourceSize.height * wRatio
            } else {
                destRect.size.width = sourceSize.width * hRatio
                destRect.size.height = boundsRect.height
            }
        }
        
        // Center in bounds
        destRect.origin.x = round(boundsRect.midX - destRect.width / 2)
        destRect.origin.y = round(boundsRect.midY - destRect.height / 2)
        
        return destRect
    }
    
    // MARK: - Mouse Events
    
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        
        let point = convert(event.locationInWindow, from: nil)
        
        if let index = indexForPoint(point) {
            selectedIndex = index
        } else {
            selectedIndex = nil
        }
        
        // Handle double-click
        if event.clickCount == 2, let index = selectedIndex {
            // Could open the image in preview
            print("Double-clicked on: \(items[index].name)")
        }
    }
    
    // MARK: - Keyboard Events
    
    override func keyDown(with event: NSEvent) {
        guard !items.isEmpty else {
            super.keyDown(with: event)
            return
        }
        
        let keyCode = event.keyCode
        var handled = true
        var newIndex = selectedIndex ?? -1
        
        switch keyCode {
        case 123: // Left arrow
            newIndex = max(0, newIndex - 1)
        case 124: // Right arrow
            newIndex = min(items.count - 1, newIndex + 1)
        case 125: // Down arrow
            newIndex = min(items.count - 1, newIndex + numColumns)
        case 126: // Up arrow
            newIndex = max(0, newIndex - numColumns)
        case 115: // Home
            newIndex = 0
        case 119: // End
            newIndex = items.count - 1
        default:
            handled = false
        }
        
        if handled {
            if newIndex >= 0 && newIndex < items.count && newIndex != selectedIndex {
                selectedIndex = newIndex
                scrollToVisible(rectForCell(at: newIndex))
            }
        } else {
            super.keyDown(with: event)
        }
    }
    
    // MARK: - Selection
    
    func selectIndex(_ index: Int?) {
        guard let index = index, index >= 0, index < items.count else {
            selectedIndex = nil
            return
        }
        selectedIndex = index
        scrollToVisible(rectForCell(at: index))
    }
    
    var currentColumns: Int {
        return numColumns
    }
}

// MARK: - Thumbnail Grid View (SwiftUI Wrapper)

/// SwiftUI wrapper for ThumbnailGridNSView
struct ThumbnailGridView: NSViewRepresentable {
    @ObservedObject var viewModel: ThumbnailGridViewModel
    
    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = NSColor.controlBackgroundColor
        
        let gridView = ThumbnailGridNSView()
        gridView.delegate = context.coordinator
        gridView.translatesAutoresizingMaskIntoConstraints = false
        
        // Connect selection changes to view model
        let coordinator = context.coordinator
        gridView.onSelectionChanged = { index in
            Task { @MainActor in
                coordinator.viewModel?.selectIndex(index)
            }
        }
        
        // Set up clip view for proper scrolling
        let clipView = NSClipView()
        clipView.documentView = gridView
        clipView.drawsBackground = true
        clipView.backgroundColor = NSColor.controlBackgroundColor
        
        scrollView.contentView = clipView
        
        // Store reference for updates
        context.coordinator.gridView = gridView
        context.coordinator.viewModel = viewModel
        
        // Set up thumbnail callback for event-driven updates
        context.coordinator.setupThumbnailCallback()
        
        return scrollView
    }
    
    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let gridView = context.coordinator.gridView else { return }
        
        // Update items if changed
        if gridView.items.map({ $0.id }) != viewModel.items.map({ $0.id }) {
            gridView.setItems(viewModel.items)
        }
        
        // Update selection if changed externally
        if gridView.selectedIndex != viewModel.selectedIndex {
            gridView.selectIndex(viewModel.selectedIndex)
        }
        
        // Update grid view frame to match scroll view width
        let contentWidth = scrollView.contentView.bounds.width
        let contentHeight = scrollView.contentView.bounds.height
        
        if contentWidth > 0 && gridView.frame.width != contentWidth {
            // Calculate the required height based on content
            let requiredHeight = gridView.intrinsicContentSize.height
            let newHeight = max(requiredHeight, contentHeight)
            
            gridView.frame = NSRect(
                x: 0,
                y: 0,
                width: contentWidth,
                height: newHeight
            )
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }
    
    class Coordinator: NSObject, ThumbnailGridDelegate {
        weak var gridView: ThumbnailGridNSView?
        weak var viewModel: ThumbnailGridViewModel?
        
        /// Set up the callback for thumbnail updates
        /// This replaces the inefficient polling mechanism with event-driven updates
        func setupThumbnailCallback() {
            guard let viewModel = viewModel, let gridView = gridView else { return }
            
            // Use the callback-based approach instead of polling
            viewModel.onThumbnailLoaded = { [weak gridView] url, image in
                guard let gridView = gridView else { return }
                // Find the index for this URL and update the grid
                if let index = gridView.items.firstIndex(where: { $0.url == url }) {
                    gridView.setThumbnail(image, for: url, at: index)
                }
            }
        }
        
        func thumbnailGrid(_ grid: ThumbnailGridNSView, needsImageFor url: URL, at index: Int) {
            guard let viewModel = viewModel else { return }
            
            // Request thumbnail - the callback will handle the update
            Task { @MainActor in
                viewModel.requestThumbnail(for: url, at: index)
            }
        }
    }
}

// MARK: - Updated ThumbnailPane

/// Main thumbnail pane view with toolbar and grid
struct ThumbnailPaneView: View {
    @ObservedObject var viewModel: ThumbnailGridViewModel
    
    var body: some View {
        VStack(spacing: 0) {
            // Toolbar at the top
            HStack {
                Button(action: { zoomIn() }) {
                    Image(systemName: "plus.magnifyingglass")
                }
                .help("Zoom In")
                
                Button(action: { zoomOut() }) {
                    Image(systemName: "minus.magnifyingglass")
                }
                .help("Zoom Out")
                
                Divider()
                    .frame(height: 16)
                
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(toolbarDividerColor)
            
            // Thumbnail grid
            ThumbnailGridView(viewModel: viewModel)
        }
    }
    
    private var statusText: String {
        let count = viewModel.items.count
        if count == 0 {
            return "No images"
        } else if count == 1 {
            return "1 image"
        } else {
            return "\(count) images"
        }
    }
    
    private func zoomIn() {
        // TODO: Implement zoom
    }
    
    private func zoomOut() {
        // TODO: Implement zoom
    }
}

// MARK: - Background Thumbnail Loading

/// Load a thumbnail in background - this is a nonisolated function that can be called from any context
/// The cache and its methods are thread-safe
/// Uses Task.detached to properly propagate QoS and avoid priority inversion
nonisolated func loadThumbnailInBackground(
    cache: Image2Cache,
    filePath: String,
    brokenImage: NSImage
) async -> NSImage {
    // Use Task.detached with explicit priority to ensure proper QoS propagation
    // This avoids priority inversion that can occur with DispatchQueue bridging
    return await Task.detached(priority: .userInitiated) {
        if cache.attemptLockOnFile(filePath) {
            let imageInfo = Image2Info(path: filePath)
            cache.createScaledImage(imageInfo)
            
            if let img = imageInfo.image {
                cache.addImage(imageInfo, forFile: filePath)
                return img
            } else {
                cache.dontAddFile(filePath)
                return brokenImage
            }
        } else {
            // Someone else is loading it, check cache
            if let img = cache.imageForKey(filePath) {
                return img
            } else {
                return brokenImage
            }
        }
    }.value
}
