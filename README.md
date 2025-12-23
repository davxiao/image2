# image2

A fast, native macOS image browser built with SwiftUI and AppKit. Browse your photo library with a Finder-like column browser, view thumbnails in a responsive grid, and preview images at full resolution—all with smooth, responsive performance.

![macOS](https://img.shields.io/badge/macOS-14.0+-blue)
![Swift](https://img.shields.io/badge/Swift-6.0-orange)
![License](https://img.shields.io/badge/License-MIT-green)

## Features

### 🗂️ Column-Based Directory Browser
- **Finder-style navigation** - Browse your file system using an intuitive multi-column interface
- **Volume detection** - Automatically detects and lists all mounted volumes
- **Smart directory filtering** - Shows only directories for clean, focused navigation
- **Permission-aware** - Gracefully handles directories you don't have access to

### 🖼️ Thumbnail Grid View
- **Lazy loading** - Thumbnails load on-demand as you scroll, keeping memory usage low
- **Wrapping grid layout** - Automatically adjusts columns based on window width
- **Keyboard navigation** - Navigate with arrow keys, Home, and End
- **Single-click selection** - Click any thumbnail to preview it full-size
- **Responsive resizing** - Grid reflows smoothly when resizing the window

### 🔍 Full-Size Preview
- **High-quality rendering** - View images at full resolution with proper scaling
- **EXIF orientation support** - Images display correctly regardless of EXIF rotation metadata
- **Aspect ratio preservation** - Images scale to fit while maintaining proportions
- **Instant preview updates** - Selection changes trigger immediate preview loading

### ⚡ Performance Optimized
- **Priority-based task coordination** - Preview loading takes priority over thumbnail generation
- **Swift 6 structured concurrency** - Modern async/await patterns for responsive UI
- **Thread-safe caching** - Efficient image cache with automatic eviction
- **Cooperative cancellation** - Directory changes cancel pending work to avoid wasted effort

## Supported Image Formats

- **JPEG** (`.jpg`, `.jpeg`)
- **PNG** (`.png`)
- **GIF** (`.gif`) - Including animated GIFs
- **HEIC/HEIF** (`.heic`, `.heif`)
- **WebP** (`.webp`)
- **TIFF** (`.tiff`, `.tif`)
- **BMP** (`.bmp`)

## Architecture Highlights

### TaskCoordinator Actor
The app uses a custom `@globalActor` to coordinate all background tasks with priority-based cancellation:
- **Folder enumeration** has highest priority and cancels all other tasks
- **Preview loading** has medium priority and cancels only previous preview tasks
- **Thumbnail generation** runs in the background at lower priority

This ensures the UI stays responsive even when browsing directories with thousands of images.

### Image2Cache
A thread-safe image cache that:
- Uses `DispatchQueue` for proper QoS propagation (avoiding priority inversion)
- Supports fast thumbnail generation using `CGImageSource`
- Handles EXIF orientation automatically
- Implements a discardable content pattern for memory efficiency

### Native AppKit + SwiftUI
The app combines the best of both frameworks:
- **SwiftUI** for declarative UI composition and state management
- **AppKit** (`NSView`, `NSSplitView`) for high-performance custom rendering
- **NSViewRepresentable** bridges for seamless integration

## Requirements

- macOS 14.0 or later
- Xcode 16.0 or later (for building)

## Building

1. Clone the repository:
   ```bash
   git clone https://github.com/davxiao/image2.git
   cd image2
   ```

2. Open in Xcode:
   ```bash
   open image2.xcodeproj
   ```

3. Build and run (⌘R)

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Author

**David Xiao** - [GitHub](https://github.com/davxiao)
