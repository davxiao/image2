//
//  TaskCoordinator.swift
//  image2
//
//  Created by Claude on 12/23/25.
//  https://github.com/davxiao/image2
//
//  Central actor for managing concurrent tasks with priority-based cancellation.
//  Implements Swift 6 structured concurrency patterns for optimal UI responsiveness.
//

import Foundation
import AppKit

// MARK: - Task Priority

/// Priority levels for different task types
/// Higher priority tasks can cancel lower priority tasks
enum ImageTaskPriority: Int, Comparable, Sendable {
    /// Folder enumeration - highest priority, cancels preview and thumbnails
    case folderEnumeration = 0
    /// Preview image loading - high priority, cancels only previous preview
    case previewImage = 1
    /// Thumbnail generation - lowest priority, runs in background
    case thumbnail = 2
    
    static func < (lhs: ImageTaskPriority, rhs: ImageTaskPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - Task Coordinator Actor

/// Actor that coordinates all background tasks with priority-based cancellation
/// Ensures UI remains responsive by properly managing task lifecycles
@globalActor
actor TaskCoordinator {
    static let shared = TaskCoordinator()
    
    // MARK: - Task Storage
    
    /// Current folder enumeration task
    private var folderTask: Task<Void, Never>?
    
    /// Current preview image loading task
    private var previewTask: Task<Void, Never>?
    
    /// Current thumbnail loading tasks, keyed by URL
    private var thumbnailTasks: [URL: Task<Void, Never>] = [:]
    
    /// Generation counter for folder changes - used to invalidate stale tasks
    private var folderGeneration: Int = 0
    
    /// Generation counter for preview changes
    private var previewGeneration: Int = 0
    
    // MARK: - Cancellation Methods
    
    /// Cancel all tasks below the specified priority
    /// - Parameter priority: Tasks with priority >= this value will be cancelled
    func cancelTasksBelow(_ priority: ImageTaskPriority) {
        switch priority {
        case .folderEnumeration:
            // Cancel everything
            cancelPreviewTask()
            cancelAllThumbnailTasks()
        case .previewImage:
            // Cancel only thumbnails (preview handles its own cancellation)
            break
        case .thumbnail:
            // Don't cancel anything
            break
        }
    }
    
    /// Cancel the current folder enumeration task
    func cancelFolderTask() {
        folderTask?.cancel()
        folderTask = nil
        folderGeneration += 1
    }
    
    /// Cancel the current preview image task
    func cancelPreviewTask() {
        previewTask?.cancel()
        previewTask = nil
        previewGeneration += 1
    }
    
    /// Cancel all thumbnail tasks
    func cancelAllThumbnailTasks() {
        for task in thumbnailTasks.values {
            task.cancel()
        }
        thumbnailTasks.removeAll()
    }
    
    /// Cancel a specific thumbnail task
    func cancelThumbnailTask(for url: URL) {
        thumbnailTasks[url]?.cancel()
        thumbnailTasks.removeValue(forKey: url)
    }
    
    // MARK: - Folder Enumeration
    
    /// Start folder enumeration - cancels all existing tasks
    /// - Parameters:
    ///   - url: The directory URL to enumerate
    ///   - onComplete: Callback with the list of image URLs found
    /// - Returns: The generation ID for this enumeration
    @discardableResult
    func startFolderEnumeration(
        for url: URL,
        supportedExtensions: Set<String>,
        onComplete: @escaping @Sendable ([URL]) -> Void
    ) -> Int {
        // Cancel all existing tasks
        cancelFolderTask()
        cancelPreviewTask()
        cancelAllThumbnailTasks()
        
        let currentGeneration = folderGeneration
        
        // Start new folder enumeration with utility QoS (normal priority)
        let task = Task(priority: .utility) { [weak self] in
            var imageURLs: [URL] = []
            
            do {
                // Check for cancellation before starting
                try Task.checkCancellation()
                
                let fileManager = FileManager.default
                let contents = try fileManager.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentTypeKey],
                    options: [.skipsHiddenFiles]
                )
                
                for fileURL in contents {
                    // Cooperative cancellation - check frequently
                    try Task.checkCancellation()
                    
                    let ext = fileURL.pathExtension.lowercased()
                    if supportedExtensions.contains(ext) {
                        imageURLs.append(fileURL)
                    }
                }
                
                // Sort by name
                imageURLs.sort { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
                
            } catch is CancellationError {
                // Task was cancelled, don't call completion
                return
            } catch {
                print("Error enumerating directory: \(error.localizedDescription)")
            }
            
            // Verify we're still the current generation before completing
            guard let self = self else { return }
            let stillValid = await self.isGenerationValid(currentGeneration, for: .folderEnumeration)
            
            if stillValid {
                onComplete(imageURLs)
            }
        }
        
        folderTask = task
        return currentGeneration
    }
    
    // MARK: - Preview Image Loading
    
    /// Start preview image loading - cancels previous preview task
    /// - Parameters:
    ///   - url: The image URL to load
    ///   - onComplete: Callback with the loaded image
    /// - Returns: The generation ID for this preview load
    @discardableResult
    func startPreviewLoad(
        for url: URL,
        onComplete: @escaping @Sendable (NSImage?) -> Void
    ) -> Int {
        // Cancel only the previous preview task
        cancelPreviewTask()
        
        let currentGeneration = previewGeneration
        
        // Start new preview loading with userInitiated priority (higher than thumbnails)
        let task = Task(priority: .userInitiated) { [weak self] in
            let image = await self?.loadPreviewImage(from: url)
            
            // Verify we're still the current generation before completing
            guard let self = self else { return }
            let stillValid = await self.isGenerationValid(currentGeneration, for: .previewImage)
            
            if stillValid && !Task.isCancelled {
                onComplete(image)
            }
        }
        
        previewTask = task
        return currentGeneration
    }
    
    /// Load a full-size preview image with EXIF orientation
    private nonisolated func loadPreviewImage(from url: URL) async -> NSImage? {
      return await Task.detached(priority: .medium) {
            // Check for cancellation
            guard !Task.isCancelled else { return nil }
            
            guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            
            var primaryIndex: Int = 0
            if #available(macOS 10.14, *) {
                primaryIndex = CGImageSourceGetPrimaryImageIndex(imageSource)
            }
            
            // Check for cancellation after potentially slow operation
            guard !Task.isCancelled else { return nil }
            
            // Create image with transform applied (respects EXIF orientation)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            
            // Get the full size for the image
            if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, primaryIndex, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int {
                
                var fullOptions = options
                fullOptions[kCGImageSourceThumbnailMaxPixelSize] = max(width, height)
                
                // Check for cancellation before creating the image
                guard !Task.isCancelled else { return nil }
                
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, primaryIndex, fullOptions as CFDictionary) {
                    return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                }
            }
            
            // Fallback: load without transform
            if let cgImage = CGImageSourceCreateImageAtIndex(imageSource, primaryIndex, nil) {
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
            
            return nil
        }.value
    }
    
    // MARK: - Thumbnail Loading
    
    /// Start thumbnail loading for a specific URL
    /// - Parameters:
    ///   - url: The image URL to create a thumbnail for
    ///   - cache: The image cache to use
    ///   - brokenImage: Placeholder for failed loads
    ///   - onComplete: Callback with the loaded thumbnail
    func startThumbnailLoad(
        for url: URL,
        cache: Image2Cache,
        brokenImage: NSImage,
        onComplete: @escaping @Sendable (NSImage) -> Void
    ) {
        // Check if already loading
        if thumbnailTasks[url] != nil {
            return
        }
        
        // Start thumbnail loading with utility priority (long-running, less urgent)
      let task = Task(priority: .utility) { [weak self] in
            // Yield to higher priority tasks
            await Task.yield()
            
            // Check for cancellation
            guard !Task.isCancelled else { return }
            
            let image = await self?.loadThumbnail(from: url, cache: cache, brokenImage: brokenImage)
            
            // Remove from tracking
            await self?.removeThumbnailTask(for: url)
            
            if !Task.isCancelled, let image = image {
                onComplete(image)
            }
        }
        
        thumbnailTasks[url] = task
    }
    
    /// Load a thumbnail image using the cache
    private nonisolated func loadThumbnail(
        from url: URL,
        cache: Image2Cache,
        brokenImage: NSImage
    ) async -> NSImage {
        return await Task.detached(priority: .utility) {
            let filePath = url.path
            
            // Check for cancellation frequently
            guard !Task.isCancelled else { return brokenImage }
            
            if cache.attemptLockOnFile(filePath) {
                // Yield to higher priority tasks
                await Task.yield()
                guard !Task.isCancelled else {
                    cache.dontAddFile(filePath)
                    return brokenImage
                }
                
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
    
    /// Remove a thumbnail task from tracking
    private func removeThumbnailTask(for url: URL) {
        thumbnailTasks.removeValue(forKey: url)
    }
    
    // MARK: - Generation Validation
    
    /// Check if a generation is still valid (not superseded by newer task)
    private func isGenerationValid(_ generation: Int, for priority: ImageTaskPriority) -> Bool {
        switch priority {
        case .folderEnumeration:
            return generation == folderGeneration
        case .previewImage:
            return generation == previewGeneration
        case .thumbnail:
            return true // Thumbnails don't use generation tracking
        }
    }
    
    // MARK: - Status
    
    /// Get the number of active thumbnail tasks
    var activeThumbnailCount: Int {
        thumbnailTasks.count
    }
    
    /// Check if a thumbnail task is active for a URL
    func isThumbnailLoading(for url: URL) -> Bool {
        thumbnailTasks[url] != nil
    }
}

// MARK: - Async Sequence for Thumbnail Updates

/// An async sequence that emits thumbnail updates as they complete
struct ThumbnailUpdateStream: AsyncSequence {
    typealias Element = (url: URL, image: NSImage)
    
    let continuation: AsyncStream<Element>.Continuation
    let stream: AsyncStream<Element>
    
    init() {
        var continuation: AsyncStream<Element>.Continuation!
        stream = AsyncStream { cont in
            continuation = cont
        }
        self.continuation = continuation
    }
    
    func makeAsyncIterator() -> AsyncStream<Element>.AsyncIterator {
        stream.makeAsyncIterator()
    }
    
    func yield(_ element: Element) {
        continuation.yield(element)
    }
    
    func finish() {
        continuation.finish()
    }
}
