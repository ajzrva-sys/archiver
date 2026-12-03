# Archiver

## Platform and stack
Native macOS utility, SwiftUI and AppKit. This local arm64 build requires macOS 26 or newer because of the bundled native tool dependencies. Swift package with a reusable archive engine, app, and Finder launcher. Bundled archive tools require no Homebrew or Python at runtime.

## Purpose and users
A local personal archive app like Keka: select or drop files, compress separately or together, and extract several archives concurrently. Finder Quick Actions and Open With share one queue with the app.

## Confirmed requirements
Create 7z, ZIP, TAR, compressed TAR variants including bzip3, and standalone BZ3 and ZSTD files. Extract RAR/RAR5 and common archives, including passwords and multipart sets. Include level, destination, encryption, and split-volume controls where supported. Keep originals by default; offer separate opt-in Trash-after-success controls for compression and extraction, with all parts of a successfully extracted multipart set included. Never permanently delete originals or overwrite existing outputs. Offer password-protected 7z filename encryption, enabled by default; ZIP cannot hide filenames. Newly extracted outputs must contain no com.apple.quarantine attribute. Preserve other metadata and never follow links when clearing quarantine.

## Operating defaults
ZIP, balanced compression, outputs beside sources, two parallel jobs, system appearance, no completed-job history. Test new archives by default and require testing before compression Trash cleanup. Clean-sharing creation excludes Mac junk and extended metadata by default; extraction preserves metadata except mandatory quarantine removal. Named extraction folders remain the default, smart layout is optional, and nested extraction is optional and off by default. Embedded archives remain alongside results; nested warnings preserve the outer original. Remember the user's separate/combined choice and destination. Quit automatically after the current run finishes or is cancelled, including opt-in Trash cleanup. Finder launches the app on demand for each new request. Keep the window open for errors, warnings, or pending prompts until resolved or dismissed. Closing the last idle window quits the app; active work continues if its progress window is closed. Native dialogs and familiar controls; a compact queue is the main surface.
