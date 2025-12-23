//
//  ContentView.swift
//  image2
//
//  Created by David Xiao on 12/19/25.
//  https://github.com/davxiao/image2

import SwiftUI
import AppKit
import Combine

// Shared color definition for toolbar and dividers
let toolbarDividerColor = Color.gray.opacity(0.1)
let toolbarDividerNSColor = NSColor.gray.withAlphaComponent(0.1)

// Directory Item Model
struct DirectoryItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let name: String
    let isDirectory: Bool
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    
    static func == (lhs: DirectoryItem, rhs: DirectoryItem) -> Bool {
        lhs.id == rhs.id
    }
}

// Column Browser View Model
class ColumnBrowserViewModel: ObservableObject {
    @Published var columns: [[DirectoryItem]] = []
    @Published var selectedItems: [Int: DirectoryItem] = [:] // columnIndex: selectedItem
    @Published var selectedDirectory: URL? = nil // The currently selected directory
    
    init() {
        loadRootVolumes()
    }
    
    func loadRootVolumes() {
        let fileManager = FileManager.default
        var items: [DirectoryItem] = []
        
        // Get all mounted volumes
        if let volumes = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: [.skipHiddenVolumes]) {
            for volume in volumes {
                let name = (try? volume.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? volume.lastPathComponent
                items.append(DirectoryItem(url: volume, name: name, isDirectory: true))
            }
        }
        
        columns = [items.sorted { $0.name < $1.name }]
        selectedItems = [:]
    }
    
    func selectItem(_ item: DirectoryItem, in columnIndex: Int) {
        // Clear selections from this column onwards
        for i in columnIndex..<columns.count {
            selectedItems.removeValue(forKey: i)
        }
        
        // Remove columns after this one
        columns = Array(columns.prefix(columnIndex + 1))
        
        // Set the new selection
        selectedItems[columnIndex] = item
        
        // If it's a directory, load its contents in the next column and update selectedDirectory
        if item.isDirectory {
            loadContents(of: item.url, atColumn: columnIndex + 1)
            selectedDirectory = item.url
        }
    }
    
    func loadContents(of url: URL, atColumn columnIndex: Int) {
        let fileManager = FileManager.default
        var items: [DirectoryItem] = []
        
        do {
            // Try to get directory contents
            let contents = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .nameKey, .isReadableKey], options: [.skipsHiddenFiles])
            
            // Process each item individually with error handling
            for itemURL in contents {
                do {
                    let resourceValues = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .nameKey, .isReadableKey])
                    let isDir = resourceValues.isDirectory ?? false
                    
                    // Only include directories that are readable
                    if isDir {
                        let name = resourceValues.name ?? itemURL.lastPathComponent
                        items.append(DirectoryItem(url: itemURL, name: name, isDirectory: isDir))
                    }
                } catch {
                    // Skip items we can't read (permission errors, etc.)
                    // This allows us to show other accessible directories
                    print("Skipping item due to error: \(itemURL.lastPathComponent) - \(error.localizedDescription)")
                }
            }
        } catch {
            // Handle directory enumeration errors (e.g., permission denied for the entire directory)
            print("Error loading directory contents for \(url.path): \(error.localizedDescription)")
        }
        
        // Sort alphabetically
        items.sort { item1, item2 in
            return item1.name.localizedCaseInsensitiveCompare(item2.name) == .orderedAscending
        }
        
        if columnIndex < columns.count {
            columns[columnIndex] = items
        } else {
            columns.append(items)
        }
    }
}

// Individual Column View
struct DirectoryColumnView: View {
    let items: [DirectoryItem]
    let columnIndex: Int
    let selectedItem: DirectoryItem?
    let onSelect: (DirectoryItem) -> Void
    
    var body: some View {
        List(items, selection: .constant(selectedItem?.id)) { item in
            HStack(spacing: 4) {
                Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                    .foregroundColor(item.isDirectory ? .blue : .gray)
                    .font(.system(size: 12))
                Text(item.name)
                    .font(.system(size: 13))
                Spacer()
                if item.isDirectory {
                    Image(systemName: "chevron.right")
                        .foregroundColor(.gray)
                        .font(.system(size: 10))
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .background(selectedItem?.id == item.id ? Color.accentColor.opacity(0.3) : Color.clear)
            .onTapGesture {
                onSelect(item)
            }
        }
        .listStyle(.plain)
        .frame(width: 200)
    }
}

// Main Directory Browser Pane
struct DirBrowserPane: View {
    @ObservedObject var viewModel: ColumnBrowserViewModel
    
    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            HStack(spacing: 0) {
                ForEach(Array(viewModel.columns.enumerated()), id: \.offset) { columnIndex, items in
                    DirectoryColumnView(
                        items: items,
                        columnIndex: columnIndex,
                        selectedItem: viewModel.selectedItems[columnIndex],
                        onSelect: { item in
                            viewModel.selectItem(item, in: columnIndex)
                        }
                    )
                    
                    if columnIndex < viewModel.columns.count - 1 {
                        Divider()
                    }
                }
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
    }
}

// MARK: - Preview Pane NSView

/// Custom NSView for displaying full-size image preview with proper scaling
/// Uses TaskCoordinator for priority-based task management
class PreviewImageNSView: NSView {
    
    private var currentImage: NSImage?
    private var currentURL: URL?
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }
    
    private func setup() {
        // Configure the view with dark gray background
        wantsLayer = true
        layer?.backgroundColor = NSColor.darkGray.cgColor
    }
    
    override var isFlipped: Bool { false }
    
    override func draw(_ dirtyRect: NSRect) {
        // Draw background
        NSColor.darkGray.setFill()
        dirtyRect.fill()
        
        // Draw image centered and scaled to fit
        guard let image = currentImage else { return }
        
        let imageSize = image.size
        guard imageSize.width > 0 && imageSize.height > 0 else { return }
        
        let viewBounds = bounds
        
        // Calculate scaled rect to fit image in view while maintaining aspect ratio
        let destRect = scaledRectToFit(imageSize: imageSize, in: viewBounds)
        
        // Draw the image
        image.draw(in: destRect, from: NSRect(origin: .zero, size: imageSize), operation: .sourceOver, fraction: 1.0)
    }
    
    /// Calculate the destination rect to fit image while maintaining aspect ratio
    private func scaledRectToFit(imageSize: NSSize, in viewBounds: NSRect) -> NSRect {
        let wRatio = viewBounds.width / imageSize.width
        let hRatio = viewBounds.height / imageSize.height
        let scale = min(wRatio, hRatio)
        
        let scaledWidth = imageSize.width * scale
        let scaledHeight = imageSize.height * scale
        
        // Center the image in the view
        let x = (viewBounds.width - scaledWidth) / 2
        let y = (viewBounds.height - scaledHeight) / 2
        
        return NSRect(x: x, y: y, width: scaledWidth, height: scaledHeight)
    }
    
    /// Load and display image for the given URL using TaskCoordinator
    /// Preview images have higher priority than thumbnails
    func loadImage(for url: URL?) {
        guard let url = url else {
            // Cancel any existing preview task when clearing
            Task {
                await TaskCoordinator.shared.cancelPreviewTask()
            }
            currentImage = nil
            currentURL = nil
            needsDisplay = true
            return
        }
        
        // Skip if same URL
        if currentURL == url {
            return
        }
        
        currentURL = url
        
        // Use TaskCoordinator for preview loading with high priority
        // This automatically cancels any previous preview task
        Task {
            await TaskCoordinator.shared.startPreviewLoad(for: url) { [weak self] image in
                // Update UI on main thread
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    // Verify we're still showing this URL
                    if self.currentURL == url {
                        self.currentImage = image
                        self.needsDisplay = true
                    }
                }
            }
        }
    }
    
    /// Handle view resizing - redraw to update scaling
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }
}

// MARK: - Preview Pane SwiftUI Wrapper

/// SwiftUI wrapper for PreviewImageNSView
struct PreviewPaneView: NSViewRepresentable {
    @ObservedObject var viewModel: ThumbnailGridViewModel
    
    func makeNSView(context: Context) -> PreviewImageNSView {
        let view = PreviewImageNSView()
        return view
    }
    
    func updateNSView(_ nsView: PreviewImageNSView, context: Context) {
        // Get the selected image URL
        let selectedURL: URL?
        if let index = viewModel.selectedIndex, index >= 0, index < viewModel.items.count {
            selectedURL = viewModel.items[index].url
        } else {
            selectedURL = nil
        }
        
        // Load the image
        nsView.loadImage(for: selectedURL)
    }
}

// Legacy PreviewPane for backward compatibility
struct PreviewPane: View {
    var body: some View {
        ZStack {
            Color(NSColor.darkGray)
            Text("No Selection")
                .foregroundColor(.white.opacity(0.5))
        }
    }
}

struct ThumbnailPane: View {
    var body: some View {
        VStack(spacing: 0) {
            // Toolbar at the top
            HStack {
                Button(action: {}) {
                    Image(systemName: "plus")
                }
                Button(action: {}) {
                    Image(systemName: "minus")
                }
                Button(action: {}) {
                    Image(systemName: "arrow.clockwise")
                }
                Spacer()
            }
            .padding(8)
            .background(toolbarDividerColor)
            
            // Main content area
            ZStack {
                Color.green.opacity(0.2)
                Text("ThumbnailPane")
                    .font(.title)
            }
        }
    }
}

// Custom NSSplitView with colored divider
class CustomSplitView: NSSplitView {
    var customDividerColor: NSColor = toolbarDividerNSColor
    var customDividerThickness: CGFloat = 4.0
    
    override var dividerThickness: CGFloat {
        return customDividerThickness
    }
    
    override func drawDivider(in rect: NSRect) {
        customDividerColor.setFill()
        rect.fill()
    }
}

// Horizontal SplitView wrapper
struct CustomHSplitView: NSViewRepresentable {
    let views: [NSView]
    
    func makeNSView(context: Context) -> NSSplitView {
        let splitView = CustomSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.customDividerColor = toolbarDividerNSColor
        splitView.customDividerThickness = 4.0
        
        for view in views {
            splitView.addArrangedSubview(view)
        }
        
        return splitView
    }
    
    func updateNSView(_ nsView: NSSplitView, context: Context) {}
}

// Vertical SplitView wrapper
struct CustomVSplitView: NSViewRepresentable {
    let views: [NSView]
    
    func makeNSView(context: Context) -> NSSplitView {
        let splitView = CustomSplitView()
        splitView.isVertical = false
        splitView.dividerStyle = .thin
        splitView.customDividerColor = toolbarDividerNSColor
        splitView.customDividerThickness = 4.0
        
        for view in views {
            splitView.addArrangedSubview(view)
        }
        
        return splitView
    }
    
    func updateNSView(_ nsView: NSSplitView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var dirBrowserViewModel = ColumnBrowserViewModel()
    @StateObject private var thumbnailViewModel = ThumbnailGridViewModel()
    
    var body: some View {
        MainContentView(
            dirBrowserViewModel: dirBrowserViewModel,
            thumbnailViewModel: thumbnailViewModel
        )
        .onChange(of: dirBrowserViewModel.selectedDirectory) { _, newDirectory in
            if let directory = newDirectory {
                thumbnailViewModel.loadDirectory(directory)
            }
        }
    }
}

/// Main content view with split panes
struct MainContentView: View {
    @ObservedObject var dirBrowserViewModel: ColumnBrowserViewModel
    @ObservedObject var thumbnailViewModel: ThumbnailGridViewModel
    
    var body: some View {
        CustomVSplitView(views: [
            NSHostingView(rootView: 
                CustomHSplitView(views: [
                    NSHostingView(rootView: DirBrowserPane(viewModel: dirBrowserViewModel).frame(minWidth: 200, minHeight: 200)),
                    NSHostingView(rootView: PreviewPaneView(viewModel: thumbnailViewModel).frame(minWidth: 200, minHeight: 200))
                ])
                .frame(minHeight: 200)
            ),
            NSHostingView(rootView: ThumbnailPaneView(viewModel: thumbnailViewModel).frame(minHeight: 150))
        ])
    }
}

#Preview {
    ContentView()
        .frame(width: 800, height: 600)
}
