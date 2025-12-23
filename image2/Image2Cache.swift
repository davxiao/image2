//
//  Image2Cache.swift
//  image2
//

import Foundation
import AppKit
import ImageIO
import Combine

// MARK: - Image Info

/// Holds metadata and image data for a cached image file
/// Thread-safe via internal locking - safe to use across threads
final class Image2Info: @unchecked Sendable {
    // Public instance variables (similar to C struct)
    // These are only written during initialization or single-threaded contexts
    nonisolated(unsafe) var modTime: time_t = 0
    nonisolated(unsafe) var fileSize: off_t = 0
    nonisolated(unsafe) var pixelSize: NSSize = .zero
    nonisolated(unsafe) var exifOrientation: UInt16 = 0
    
    nonisolated(unsafe) var image: NSImage?
    nonisolated let path: String
    
    // Content access counter for discardable content pattern
    private var accessCounter: Int = 1  // Start at 1 so NSCache doesn't evict immediately
    private let lock = NSLock()
    
    nonisolated init(path: String) {
        self.path = path
        
        // Get file stats
        var statBuf = stat()
        if stat(path, &statBuf) == 0 {
            self.modTime = statBuf.st_mtimespec.tv_sec
            self.fileSize = statBuf.st_size
        }
    }
    
    var pixelSizeAsString: String {
        return "\(Int(pixelSize.width))x\(Int(pixelSize.height))"
    }
    
    func loadFullSizeImage() -> NSImage? {
        guard let imageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
            return nil
        }
        
        let imageType = CGImageSourceGetType(imageSource) as String?
        var primaryIndex: Int = 0
        
        if #available(macOS 10.14, *) {
            primaryIndex = CGImageSourceGetPrimaryImageIndex(imageSource)
        }
        
        // Special handling for animated GIFs
        if imageType == "com.compuserve.gif" && CGImageSourceGetCount(imageSource) > 1 {
            image = NSImage(contentsOfFile: path)
        } else if let cgImage = CGImageSourceCreateImageAtIndex(imageSource, primaryIndex, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            image = NSImage(cgImage: cgImage, size: .zero)
        }
        
        return image
    }
    
    // MARK: - Discardable Content Pattern
    
    @discardableResult
    func beginContentAccess() -> Bool {
        lock.lock()
        accessCounter += 1
        lock.unlock()
        return true
    }
    
    func endContentAccess() {
        lock.lock()
        if accessCounter > 0 {
            accessCounter -= 1
        }
        lock.unlock()
    }
    
    func discardContentIfPossible() {
        lock.lock()
        if accessCounter == 0 {
            image = nil
        }
        lock.unlock()
    }
    
    var isContentDiscarded: Bool {
        return image == nil
    }
}

// MARK: - Image Cache

/// Thread-safe image cache with pending file tracking and thumbnail generation
/// Uses DispatchQueue for thread safety with proper QoS propagation
/// Avoids priority inversion issues that can occur with NSLock
final class Image2Cache: @unchecked Sendable {
    // These properties are only set during initialization or on main thread
    nonisolated(unsafe) var rotatable: Bool = false
    nonisolated(unsafe) var fastThumbnails: Bool = false
    nonisolated(unsafe) var boundingSize: NSSize = NSSize(width: 160, height: 160)
    
    // All these properties are thread-safe via serial queue
    private nonisolated(unsafe) let cache: NSCache<NSString, Image2Info>
    private nonisolated(unsafe) var pending = Set<String>()
    // Use DispatchQueue instead of NSLock - GCD properly propagates QoS to avoid priority inversion
    private let cacheQueue = DispatchQueue(label: "com.image2.cache", qos: .userInitiated)
    
    private nonisolated(unsafe) var cachingShouldStop = false
    
    // Workaround for NSCache eviction issues (similar to stupidCacheWorkaround)
    private let maxCount: Int  // Int is Sendable
    private nonisolated(unsafe) var orderedKeys: [String]?
    private nonisolated(unsafe) var workaroundDict: [String: Image2Info]?
    
    var boundingWidth: CGFloat {
        return boundingSize.width
    }
    
    init(capacity: Int) {
        self.maxCount = capacity
        
        cache = NSCache<NSString, Image2Info>()
        cache.countLimit = capacity
        cache.evictsObjectsWithDiscardedContent = true
        
        // Use workaround for small caches
        if capacity < 20 {
            orderedKeys = []
            workaroundDict = [:]
        }
    }
    
    // MARK: - Content Access
    
    func beginAccess(_ key: String) {
        cache.object(forKey: key as NSString)?.beginContentAccess()
    }
    
    func endAccess(_ key: String) {
        cache.object(forKey: key as NSString)?.endContentAccess()
    }
    
    // MARK: - Image Scaling
    
    private nonisolated func scaleImage(_ original: NSImage, boundingSize: NSSize, rotatable: Bool, imageInfo: Image2Info) {
        guard let rep = original.representations.first else {
            imageInfo.image = original
            return
        }
        
        var oldSize = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        if oldSize.width == 0 || oldSize.height == 0 {
            oldSize = original.size
        }
        
        guard oldSize.width > 0 && oldSize.height > 0 else {
            return  // Bad image
        }
        
        imageInfo.pixelSize = oldSize
        
        var maxSize = boundingSize
        if rotatable && (maxSize.height > maxSize.width) != (oldSize.height > oldSize.width) {
            maxSize = NSSize(width: boundingSize.height, height: boundingSize.width)
        }
        
        if oldSize.width <= maxSize.width && oldSize.height <= maxSize.height {
            imageInfo.image = original
            if oldSize != original.size {
                original.size = oldSize
            }
        } else {
            // Scale down
            let wRatio = maxSize.width / oldSize.width
            let hRatio = maxSize.height / oldSize.height
            
            var newSize: NSSize
            if wRatio < hRatio {
                newSize = NSSize(width: maxSize.width, height: oldSize.height * wRatio)
            } else {
                newSize = NSSize(width: oldSize.width * hRatio, height: maxSize.height)
            }
            
            newSize.width = max(1, floor(newSize.width))
            newSize.height = max(1, floor(newSize.height))
            
            original.size = newSize
            let scaledImage = NSImage(size: newSize)
            scaledImage.lockFocus()
            original.draw(at: .zero, from: NSRect(origin: .zero, size: newSize), operation: .copy, fraction: 1.0)
            scaledImage.unlockFocus()
            
            imageInfo.image = scaledImage
        }
    }
    
    private nonisolated func scaleCGImage(_ imageSource: CGImageSource, boundingSize: CGSize, imageInfo: Image2Info, fastThumbnails: Bool) {
        var primaryIndex: Int = 0
        if #available(macOS 10.14, *) {
            primaryIndex = CGImageSourceGetPrimaryImageIndex(imageSource)
        }
        
        let imageType = CGImageSourceGetType(imageSource) as String?
        
        // Read EXIF orientation from image properties
        if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, primaryIndex, nil) as? [CFString: Any],
           let orientation = properties[kCGImagePropertyOrientation] as? UInt16 {
            imageInfo.exifOrientation = orientation
        }
        
        // Get full image
        let options: [CFString: Any] = fastThumbnails ? [kCGImageSourceShouldCache: false] : [:]
        guard let fullImage = CGImageSourceCreateImageAtIndex(imageSource, primaryIndex, options as CFDictionary) else {
            return
        }
        
        let fullSize = CGSize(width: fullImage.width, height: fullImage.height)
        imageInfo.pixelSize = fullSize
        
        // Handle animated GIFs
        if imageType == "com.compuserve.gif" && CGImageSourceGetCount(imageSource) > 1 {
            imageInfo.image = NSImage(contentsOfFile: imageInfo.path)
            return
        }
        
        if !fastThumbnails {
            let maxLen = 1.5 * boundingSize.width
            if fullSize.width < maxLen && fullSize.height < maxLen {
                imageInfo.image = NSImage(cgImage: fullImage, size: .zero)
            } else {
                // Scale down for large images
                guard let colorSpace = fullImage.colorSpace else {
                    return
                }
                
                var newSize = boundingSize
                if (newSize.height > newSize.width) != (fullSize.height > fullSize.width) {
                    newSize = CGSize(width: boundingSize.height, height: boundingSize.width)
                }
                
                let wRatio = newSize.width / fullSize.width
                let hRatio = newSize.height / fullSize.height
                
                if wRatio < hRatio {
                    newSize.height = floor(fullSize.height * wRatio)
                } else {
                    newSize.width = floor(fullSize.width * hRatio)
                }
                
                if let context = CGContext(
                    data: nil,
                    width: Int(newSize.width),
                    height: Int(newSize.height),
                    bitsPerComponent: fullImage.bitsPerComponent,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: fullImage.bitmapInfo.rawValue
                ) {
                    context.interpolationQuality = .high
                    context.draw(fullImage, in: CGRect(origin: .zero, size: newSize))
                    
                    if let scaledImage = context.makeImage() {
                        imageInfo.image = NSImage(cgImage: scaledImage, size: .zero)
                    }
                }
            }
            return
        }
        
        // Fast thumbnails mode - always apply EXIF orientation transform
        var thumbnailOptions: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: boundingSize.width,
            kCGImageSourceCreateThumbnailWithTransform: true  // Apply EXIF orientation
        ]
        
        let isJPEG = imageType == "public.jpeg"
        let isHEIC = imageType == "public.heic"
        let embeddedThumbSize: CGFloat = isJPEG ? 160 : isHEIC ? 320 : 0
        
        let key: CFString = boundingSize.width > embeddedThumbSize ?
            kCGImageSourceCreateThumbnailFromImageAlways :
            kCGImageSourceCreateThumbnailFromImageIfAbsent
        thumbnailOptions[key] = true
        
        if let thumb = CGImageSourceCreateThumbnailAtIndex(imageSource, primaryIndex, thumbnailOptions as CFDictionary) {
            imageInfo.image = NSImage(cgImage: thumb, size: .zero)
        }
    }
    
    nonisolated func createScaledImage(_ imageInfo: Image2Info) {
        guard imageInfo.fileSize > 0 else {
            return  // NSImage crashes on zero-length files
        }
        
        let path = imageInfo.path
        let ext = (path as NSString).pathExtension.lowercased()
        
        // Check if format is not supported by CGImageSource
        let nonCGFormats = ["pdf", "svg"]
        if nonCGFormats.contains(ext) {
            if let img = NSImage(contentsOfFile: path) {
                if fastThumbnails {
                    scaleImage(img, boundingSize: boundingSize, rotatable: rotatable, imageInfo: imageInfo)
                } else {
                    imageInfo.image = img
                    imageInfo.pixelSize = img.size
                }
            }
        } else {
            guard let imageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
                return
            }
            
            scaleCGImage(imageSource, boundingSize: boundingSize, imageInfo: imageInfo, fastThumbnails: fastThumbnails)
        }
    }
    
    func createFullsizeImage(_ imageInfo: Image2Info) {
        guard imageInfo.fileSize > 0 else {
            return
        }
        
        let path = imageInfo.path
        let ext = (path as NSString).pathExtension.lowercased()
        let nonCGFormats = ["pdf", "svg"]
        
        if nonCGFormats.contains(ext) {
            if let img = NSImage(contentsOfFile: path) {
                imageInfo.image = img
                imageInfo.pixelSize = img.size
            }
        } else {
            _ = imageInfo.loadFullSizeImage()
            imageInfo.pixelSize = imageInfo.image?.size ?? .zero
        }
    }
    
    // MARK: - Caching Operations
    
    func cacheFile(_ path: String) {
        cacheFile(path, fullSize: false)
    }
    
    func cacheFile(_ path: String, fullSize: Bool) {
        guard attemptLockOnFile(path) else {
            return
        }
        
        let imageInfo = Image2Info(path: path)
        
        if fullSize {
            createFullsizeImage(imageInfo)
        } else {
            createScaledImage(imageInfo)
        }
        
        // Provide fallback image if loading failed
        if imageInfo.image == nil {
            imageInfo.image = NSImage(named: NSImage.cautionName)
        }
        
        addImage(imageInfo, forFile: path)
    }
    
    nonisolated func attemptLockOnFile(_ path: String) -> Bool {
        // Use DispatchQueue.sync - GCD automatically propagates QoS to avoid priority inversion
        return cacheQueue.sync {
            // Check if already cached or caching should stop
            if cache.object(forKey: path as NSString) != nil || cachingShouldStop {
                return false
            }
            
            // If file is already being loaded by another thread, don't wait - return immediately
            // This avoids priority inversion issues where a high-priority thread waits on a low-priority thread
            if pending.contains(path) {
                return false
            }
            
            // Mark file as pending and allow caller to proceed with loading
            pending.insert(path)
            return true
        }
    }
    
    nonisolated func addImage(_ imageInfo: Image2Info, forFile path: String) {
        cacheQueue.async { [self] in
            pending.remove(path)
            
            if !cachingShouldStop {
                cache.setObject(imageInfo, forKey: path as NSString)
                
                // Workaround for NSCache eviction issues
                if var keys = orderedKeys, var dict = workaroundDict {
                    if cache.object(forKey: path as NSString) == nil {
                        if keys.count == maxCount {
                            let oldKey = keys.removeFirst()
                            dict.removeValue(forKey: oldKey)
                        }
                        keys.append(path)
                        dict[path] = imageInfo
                        
                        orderedKeys = keys
                        workaroundDict = dict
                    }
                }
            }
        }
    }
    
    nonisolated func dontAddFile(_ path: String) {
        cacheQueue.async { [self] in
            pending.remove(path)
        }
    }
    
    // MARK: - Retrieval
    
    func infoForKey(_ key: String) -> Image2Info? {
        if let dict = workaroundDict, let info = dict[key] {
            return info
        }
        return cache.object(forKey: key as NSString)
    }
    
    nonisolated func imageForKey(_ key: String) -> NSImage? {
        return cache.object(forKey: key as NSString)?.image
    }
    
    func imageForKeyInvalidatingCacheIfNecessary(_ key: String) -> NSImage? {
        if let imageInfo = cache.object(forKey: key as NSString) {
            // Check if file has been modified
            var statBuf = stat()
            let modTime: time_t
            if stat(key, &statBuf) == 0 {
                modTime = statBuf.st_mtimespec.tv_sec
            } else {
                modTime = 0
            }
            
            if modTime == imageInfo.modTime {
                return imageInfo.image
            }
            
            removeImageForKey(key)
        } else if let dict = workaroundDict, let imageInfo = dict[key] {
            return imageInfo.image
        }
        
        return nil
    }
    
    func removeImageForKey(_ key: String) {
        cacheQueue.async { [self] in
            // If file is pending or not in cache, skip removal
            if !pending.contains(key), cache.object(forKey: key as NSString) != nil {
                cache.removeObject(forKey: key as NSString)
                
                if var keys = orderedKeys, var dict = workaroundDict {
                    keys.removeAll { $0 == key }
                    dict.removeValue(forKey: key)
                    orderedKeys = keys
                    workaroundDict = dict
                }
            }
        }
    }
    
    func removeAllImages() {
        cacheQueue.async { [self] in
            cache.removeAllObjects()
            pending.removeAll()
            orderedKeys?.removeAll()
            workaroundDict?.removeAll()
        }
    }
    
    // MARK: - Caching Control
    
    func abortCaching() {
        cachingShouldStop = true
    }
    
    func beginCaching() {
        cachingShouldStop = false
    }
}

// MARK: - Utility Functions

func fileSize2String(_ fileSize: UInt64) -> String {
    let units = ["KB", "MB", "GB"]
    
    if fileSize < 1024 {
        return "\(fileSize) bytes"
    }
    
    var n = Double(fileSize)
    var i = 0
    
    while i < units.count {
        n /= 1024.0
        if n < 1024 || i == units.count - 1 {
            break
        }
        i += 1
    }
    
    return String(format: "%.1f %@", n, units[i])
}
