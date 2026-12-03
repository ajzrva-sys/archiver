# Archiver

A native Mac archive app with a shared compression/extraction queue and two Finder Quick Actions. This local arm64 build targets macOS 26 or newer. All non-system archive tools are included; the installed app needs neither Homebrew nor Python.

Open `/Applications/Archiver.app`, choose **Compress…** or **Extract…**, or drop files on the window or Dock icon. Dropped archives extract immediately; other files open compression options. Use **Compress…** explicitly to put existing archives into another archive.

**Archiver → Settings…** (⌘,) provides General, Compression, and Extraction tabs for queue performance, compression defaults, destinations, filename encryption, and the separate Trash options. Changes are saved immediately and shared with the operation controls.

Settings opens only when requested; launching or reopening Archiver does not automatically open or restore it.

Compression supports ZIP, 7z, TAR, TAR.GZ, TAR.BZ2, TAR.BZ3, TAR.XZ, TAR.ZST, and standalone BZ3 and ZSTD. Choose one combined archive or one archive per selected item, compression level, destination, and—for ZIP/7z—AES encryption and split volumes. BZ3 creates one `.bz3` per regular file; use TAR.BZ3 for folders or combined selections. `.tar.bz3` and `.tbz3` extract as tar archives. ZSTD creates one `.zst` per regular file; use TAR.ZST for folders or combined selections. Both `.zst` and `.zstd` extract. RAR/RAR5 extraction is supported; RAR creation is not included. Multipart sets are grouped once, including when several parts are selected: standard `.7z.001`/`.zip.001`, leading-number `.001.7z`/`.001.zip`, and multipart RAR.

The bundled engine requires printable ASCII passwords when creating encrypted ZIP files. Choose 7z to create an archive with a Unicode password. For password-protected 7z archives, **Encrypt filenames** hides the file listing and is on by default. ZIP supports encrypted contents but cannot hide filenames.

If extraction fails checksum verification, **Extract anyway — keep damaged files** retries that job and keeps the available bytes in a separate **(Damaged)** folder. The result stays visible with a warning. This does not repair missing or damaged data; original archives always stay in place during recovery. Other errors, cancellation, passwords, and path/link checks still apply. Nested extraction is skipped during this recovery attempt.

New archives are tested before publication by default. Testing is required when moving compression originals to Trash. This checks integrity and readability, including the entire split-volume set, rather than comparing source hashes; plain TAR has no payload checksums. **Clean sharing** is the default for creation: omit `.DS_Store`, `__MACOSX`, AppleDouble sidecars, resource forks, and extended attributes without changing originals. Choose **Preserve metadata** to retain the previous creation behavior. TAR.GZ, TAR.BZ2, and TAR.BZ3 compression use bundled parallel compressors and the job's selected core allocation. bzip3 uses at most 64 threads. Fast, Balanced, and Smallest select 8, 16, and 64 MiB blocks; larger blocks improve the ratio and need about six times that much memory.

Clean sharing tolerates a folder-only filesystem change-time update when its contents, identity, modification time, permissions, ownership, and flags still match, because extended folder metadata is excluded from that archive. File changes remain protected, and Preserve metadata keeps the stricter folder check.

Name single/combined archives directly, or add remembered prefixes/suffixes to separate archive names. **Named folder** remains the extraction default; when the archive already contains a sole folder with the same name, it reuses that folder instead of creating duplicate nested folders. Repeated same-named folder layers are collapsed when this preserves all entries and relative links. **Smart layout** also avoids an extra wrapper for a single safe top-level item. Manual **Extract…** opens setup options; Finder/Open With/drop requests still queue immediately with saved defaults.

**Extract archives within archives** is optional and starts off. It recursively extracts recognized embedded archive sets, keeping their archive files alongside the results. Nested passwords can be skipped separately from cancelling the job. A failed or skipped child leaves usable results and a warning, keeps the outer original out of Trash, and keeps the window open. Recursion is limited to 16 levels and 1,000 embedded archive sets per outer job. Every published extracted entry, including retained nested archives and AppleDouble files, is checked for quarantine removal without following symlinks.

The queue runs two jobs at a time by default; the window menu allows one through four. **Use all cores per job** is enabled by default for compression and extraction. Turn it off to share a bounded CPU budget between jobs. The format and codec determine how much work can run in parallel; some decompression streams remain serial even when all cores are enabled. Jobs have independent progress, cancellation, retry, and Reveal in Finder. Archiver quits after the current run finishes or is cancelled, including any requested Trash cleanup. Errors, warnings, and pending prompts keep it open until resolved or dismissed. Closing the last idle window quits the app; closing a progress window leaves work running until it finishes, and any failure or warning brings the window back. Finder launches Archiver again for the next request. Quitting offers to cancel unfinished work or keep running. Successful and stopped cancelled jobs disappear immediately. Only active jobs and unresolved failures/warnings remain; problems can be dismissed, and no completed-job history is kept.

Sources stay in place by default. **Move originals to Trash after compression** is available in compression setup. **Move archives to Trash after extraction** is a separate extraction option. Both start off, remember your choice, and apply only to newly queued jobs. Cleanup runs only after successful output publication; extraction also trashes the other parts of the same multipart archive set. Changed sources are retained; warnings identify the affected relative path and the changed filesystem fields, including metadata-related change times. Any Trash failure is reported while the completed output stays available. Nothing is permanently deleted.

After extraction, a change to an archive’s filesystem change time alone does not block finalization, saved-extraction recovery, or Trash cleanup. Recovery still checks archive identity, size, and modification time; Trash cleanup also checks permissions, ownership, and flags. Compression keeps its stricter content/metadata checks.

Existing output names receive numbered alternatives. Each extraction is staged separately and published into its own folder only after success. Archiver removes and verifies absence of `com.apple.quarantine` from its extracted outputs without following symlinks, preserving other extended attributes. It does not remove quarantine from original archives or change system security settings. Passwords are never saved in preferences, request files, or process arguments.

Archive listings are checked incrementally, so archives with many files can exceed the former 32 MB listing limit while retaining path and link checks. Individual listing fields remain bounded.

TAR extraction, including compressed TAR variants, preserves external and dangling symbolic links without following them. Files cannot be extracted through directory symlinks, and quarantine cleanup operates on links themselves. Other formats retain the stricter external-link check.

Once unpacking finishes, the decompressed TAR copy is removed. Cleanup or publication failures keep the extracted directory in its private staging folder. Retry resumes cleanup without unpacking again. A staging folder left by a crash, with no saved extraction, is removed when the next operation uses that destination. Reopening the unchanged archive with the same extraction options also resumes a saved extraction. Read-only files keep their permissions: cleanup first checks whether quarantine exists, temporarily enables owner writes only when needed, and restores the original mode even if removal fails. Passwords are never included in recovery records.

## Finder integration

**Compress…** opens the selection in the compression setup. **Extract Archives** queues extraction using the saved extraction destination. Both actions share the existing app instance. The bundled launcher sends private request files and returns after opening the app; operation results remain visible in the queue.

Choose **File → Make Default Archive App…** to make Archiver open ZIP, 7z, RAR, and TAR files by default. Complete any confirmation macOS displays; Archiver reports success only after checking all four associations.

The installer backs up the previous TAR.ZST and extraction workflows, preserves the unrelated WebM action, installs the two unified actions, and refreshes Services registration. Backups live under `~/Library/Application Support/Archiver/Backups/` and include previous service visibility preferences.

## Build, verify, install

```sh
swift test
bash Scripts/build-app.sh
xcrun swift Scripts/install.swift
```

The release bundle is generated at `dist/Archiver.app` and installed at `/Applications/Archiver.app`. It is ad-hoc signed for local use. Component versions, source links, and hashes are recorded in `Resources/dependencies.json`; license notices ship in the app. Creating a distributable notarized release is a separate signing step.

Tests use temporary fixtures and the bundled tools. RAR fixtures and their provenance are in `Tests/Fixtures/`.
