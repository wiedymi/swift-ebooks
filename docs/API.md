# BookKit API

BookKit has two entry points:

- `BookReader` and `BookReaderView` for a complete app reading session;
- `Book.open` for parsing and normalized publication data without UI.

Session and view operations run on `@MainActor`. Parsing runs off the main actor;
persistence is actor-owned.

## Open a reader

```swift
let reader = try await BookReader.open(from: fileURL)
```

Existing data and deferred providers are also accepted:

```swift
let fromData = try await BookReader.open(
    source: .data(payload, fileName: "novel.epub")
)

let fromProvider = try await BookReader.open(
    source: .dataProvider(fileName: "novel.fb2") {
        try loadPublicationData()
    }
)
```

Providers return complete `Data`; their allocations cannot be limited by BookKit.
File and network sources enforce byte limits during reads.

An already parsed or programmatically constructed model can start a session:

```swift
let reader = try await BookReader(book: book)
```

## Library metadata

`book.metadata` exposes optional `summary`, `series`, `seriesPosition`, and
`coverAssetID` fields. EPUB supports standard series collection metadata and
Calibre series fields. FB2 uses its title information; CBZ uses ComicInfo.
Missing metadata remains `nil`. Series positions must be finite and between
zero and 1,000,000. `coverAssetID` refers to an asset in `book.assets`.

## Configuration

```swift
let configuration = BookReader.Configuration(
    openOptions: OpenOptions(
        allowsNetwork: false,
        tempDirectory: appTemporaryDirectory,
        fileAccess: SandboxFileAccessPolicy(),
        maxSourceBytes: 512 * 1024 * 1024,
        maxResourceBytes: 64 * 1024 * 1024,
        maxArchiveUncompressedBytes: 1024 * 1024 * 1024,
        maxArchiveEntries: 10_000
    ),
    stateStore: FileReaderStateStore(directory: stateDirectory),
    linkPolicy: AppLinkPolicy(),
    preferences: .default,
    accessibility: .default,
    plugins: [],
    activatesRemoteCommands: true,
    remoteCommandSkipInterval: 15,
    showsSpread: false
)

let reader = try await BookReader.open(
    from: fileURL,
    configuration: configuration
)
```

Network access is off by default. Source, resource, archive, and decoder bounds
are enforced before ordinary rendering or playback.

## Present every format

```swift
BookReaderView(reader: reader)
```

The view selects the engine and handles viewport, page, link, and playback callbacks.
For WebKit books, keep the view mounted while it lays out the first page. It
stays transparent until the initial layout and position restore finish or fail.
The host can show a matching paper color behind it and delay page labels until
the position is ready. Presentation errors still arrive through the reader events.

## Observable state

`BookReader` conforms to `ObservableObject` and exposes read-only published state:

| Property | Meaning |
| --- | --- |
| `book` | Normalized immutable publication model |
| `position` | Persistence-oriented section/page/track position |
| `locator` | Position plus href and total publication progression |
| `preferences` | Reading mode, theme, and typography |
| `accessibility` | Effective accessibility configuration |
| `bookmarks` | Persisted bookmarks |
| `canGoBack`, `canGoForward` | Jump-history availability |
| `isPreparingFirstPage` | Waiting for the first WebKit layout and saved position |
| `pageCount`, `pageMap` | Current pagination information |
| `selection` | Current reflow or native PDF selection |
| `decorations` | Active highlight, search, and speech marks |
| `speech` | Observable speech controller, created when first used |
| `contentHeight` | Current reflow content height |
| `visiblePageIndices` | Visible fixed-page indexes |
| `playback` | Audiobook state, or `nil` for visual books |
| `lastError` | Most recently reported engine error |

`showsSpread` is writable and updates `BookReaderView` directly. The capability
properties `isAudiobook`, `supportsSpreads`, and `capabilities` help hosts show
supported controls. A supported text feature can still have no text in an image-only book.

## Navigation

```swift
try await reader.next()
try await reader.previous()
try await reader.go(to: position)
try await reader.go(to: locator)
try await reader.go(to: tableOfContentsItem)

_ = try await reader.goBack()
_ = try await reader.goForward()
```

The same methods navigate chapters, fixed pages, PDF pages, and audiobook tracks.
Audiobook destinations containing timestamps seek playback as part of the same
operation.

`Position` is designed for persistence. `Locator` adds the section href and total
publication progression. `TOCNode` preserves hierarchical navigation through
`children`; `flattened` is available for flat UI.

## Preferences and accessibility

```swift
try await reader.setReadingMode(.paginated)
try await reader.setTheme(.dark)
try await reader.setTypography(
    Typography(fontFamily: "New York", fontSize: 20, lineHeight: 1.6)
)

try await reader.setAccessibility(
    ReaderAccessibilitySettings(
        isVoiceOverEnabled: true,
        forceScrollWhenVoiceOverEnabled: true,
        prefersReducedMotion: false,
        announcesPositionChanges: true
    )
)
```

`setPreferences` applies all reading preferences in one operation. Preference
changes use the same shared state owner for visual books and audiobooks.
`Theme.customCSS` updates the open chapter and is removed when the theme changes.
For reflowable text, set the side margins with a CSS length such as
`:root { --bookkit-page-margin: 14px; }`. The default is 24 CSS pixels.
Each margin is limited to 20% of the viewport width. The space between
columns uses twice the side margin so page turns stay aligned.
Exact location jumps are immediate; the navigation call does not leave a scroll
animation in progress.

`BookReaderView` follows system VoiceOver and reduced-motion settings by default.
Use `observesSystemAccessibility: false` when the app supplies those settings.
VoiceOver is the system screen reader; the speech API below is a separate feature.

## Persistence and bookmarks

BookKit includes in-memory and file-backed state stores. Apps can implement
`ReaderStateStore` for a database, app group, or cloud service.

```swift
let bookmark = try await reader.addBookmark(note: "Important")
try await reader.updateBookmark(id: bookmark.id, note: "Review")
try await reader.removeBookmark(id: bookmark.id)
```

Snapshots contain position, preferences, bookmarks, and update time. File stores
use fixed-length hashed names and can read older state files. Scroll position is
saved after 300 ms without a new position event. Saves run in order.

```swift
try await reader.saveState() // Throws storage errors; the app can retry.
await reader.shutdown()     // Saves, stops speech, and reports errors in lastError.
```

`BookReaderView` also saves when the scene becomes inactive. Apps with a custom
view must call `saveState()` before backgrounding and `shutdown()` when closing.

## Audiobook playback

For a standalone audio file that your app owns, use `OpenOptions(usesFileBackedAudio: true)`.
Keep the original file readable and unchanged until the reader shuts down.
BookKit maps it for inspection and plays it from the same URL. The audio asset
has no embedded data. Default options still embed the audio, so a temporary
import URL can go away after opening. Packaged audio uses one temporary file
per referenced resource in each session.

When `reader.playback` is non-`nil`, the same reader also provides:

```swift
try await reader.play()
try await reader.pause()
try await reader.seek(toTimestamp: 90)
try await reader.skip(by: -15)
try reader.setPlaybackRate(1.25)
try reader.setPauseAtEndOfTrack(true)
```

`BookReaderPlaybackState` contains status, current position, rate, track duration,
duration-weighted total progression, and `pausesAtEndOfTrack`. Set this option to
pause once at the next natural track end. The next track is ready at its start.
Seeking or skipping keeps the option active. Pass `false` to cancel it. The last
track ends the book. Play then starts the book again unless you moved elsewhere.

Timestamps in `seek(toTimestamp:)` are absolute within the audio file. The Lock
Screen shows elapsed time from the start of the current chapter. To ignore a drag
that finishes after a track change, pass the starting track index to
`seek(toTimestamp:ifCurrentTrack:)`.

Configuration enables remote commands and Now Playing. To remove them, call
`shutdown()`.

```swift
await reader.shutdown()
```

`shutdown` also persists the final position and removes temporary audio unless
requested otherwise.

## Events

Published properties are the primary state API. Each access to `reader.events`
creates an independent broadcast stream for edge-triggered integration work:

```swift
let events = reader.events

Task { @MainActor in
    for await event in events {
        switch event {
        case let .linkActivated(url, _, .openExternally):
            open(url)
        case let .bridgeMessage(name, payload):
            handlePluginMessage(name, payload)
        case let .error(error):
            show(error)
        default:
            break
        }
    }
}
```

`BookReaderEvent` also reports locators, pagination, selection, history,
preferences, accessibility, decoration taps, playback changes, track changes,
and playback completion.

## Links

Internal destinations navigate natively. External URLs are blocked by default.
Inject a `LinkPolicy` to classify URLs:

```swift
struct AppLinkPolicy: LinkPolicy {
    func action(for url: URL, context: LinkContext) async -> LinkAction {
        switch url.scheme?.lowercased() {
        case "http", "https": .openExternally
        case "bookkit", nil: .follow
        default: .block
        }
    }
}
```

`BookReaderView` routes PDF and fixed-page links through the configured policy.
The host remains responsible for opening `.openExternally` URLs after receiving
the event.

## Search and highlights

```swift
let results = try await reader.search(
    "example", options: SearchOptions(diacriticSensitive: false, maximumResults: 500)
)
if let result = results.first {
    try await reader.go(to: result.position)
}

let marks = try await reader.highlightSelection(
    style: DecorationStyle(backgroundColor: "#ffe58f", underlineColor: "#b26a00")
)
let savedData = try JSONEncoder().encode(marks)
// Store savedData in the app's annotation store.

let restored = try JSONDecoder().decode([Decoration].self, from: savedData)
try await reader.setDecorations(restored, in: .highlight)
try await reader.clearDecorations(in: .highlight)
try await reader.clearSelection()
```

Search returns all non-overlapping matches up to the requested limit, with real
text previews. `Book.search` and `SearchIndex.find` use the same matching rules.
`Book.search` runs off the main actor and supports task cancellation. The optional
synchronous `SearchIndex` retains extracted text; build it off the main actor.

HTML extraction decodes entities and excludes markup, scripts, metadata, hidden
attributes, and common inline hidden styles. It does not evaluate external CSS.
Image-only pages have no searchable text unless the publication supplies OCR.

`Position.textRange` and `Locator.textRange` contain UTF-16 offsets in normalized
chapter text, the exact quote, and nearby text. Native reflow and PDF rendering
use these fields to locate a sentence across elements or line breaks. Changed
text is searched again using its context; an ambiguous match is not used.
This is not a canonical EPUB CFI API.

`ReaderSelection.locators` contains all selected ranges, including multiple PDF
pages. `highlightSelection` returns one `Decoration` per range. The app stores
these values with its notes and restores them with `setDecorations`.
`ReaderSelection.range.bounds` is in content-view coordinates, in points.

The `.highlight`, `.search`, and `.tts` groups are independent. Overlapping reflow
styles use that order, with speech last. Applying marks preserves text selection
and publisher styles. PDF supports background and underline marks with `#RGB`,
`#RRGGBB`, or `#RRGGBBAA` colors; it does not recolor printed text. Bitmap pages
use `fixedPageOverlay` for app-supplied regions.

## Speech and dubbing

```swift
reader.speech.highlightStyle = DecorationStyle(backgroundColor: "#d0ebff")
reader.speech.followsText = true
reader.speech.highlightsText = true
reader.speech.continuesAcrossSections = true
reader.speech.start(options: SpeechOptions(language: "en-US", rate: 0.45))
reader.speech.pause()
reader.speech.resume()
reader.speech.stop()
```

Observe `speech.state`, `speech.currentText`, and `speech.spokenLocation`. The last
property contains the current word or phrase when the engine reports it. Default
marks cover the current sentence. Set `highlightsText` to false and apply your own
marks from `spokenLocation` for different behavior. Controls observe the speech
controller itself, as shown in the example app.

Speech starts at the sentence containing the supplied locator, current selection,
or current reading position. Long sentences are split into at most 2,000 UTF-16
units. `SystemReaderSpeechEngine.availableVoices` lists installed voices; pass a
voice's identifier in `SpeechOptions`. Missing requested voices or languages fail
with an error. The app controls its audio session and background-audio capability.
`SystemReaderSpeechEngine(usesApplicationAudioSession: false)` instead lets the
system manage a separate speech audio session on iOS, tvOS, and visionOS.

For a custom voice or recorded dub, inject a session-owned `ReaderSpeechEngine`
through `Configuration.speechEngine`. Its `speak` call must remain active until
playback ends, and must finish on stop or cancellation. Word callbacks use UTF-16
offsets in the supplied text. Remote service access belongs to that engine.

An app can also drive its own player without implementing a speech engine:

```swift
let parts = try await reader.book.readingText(inSection: 0, maximumUTF16Length: 1_000)
// Each part has text and a source locator for the app's voice or translation service.
if let cue = parts.first {
    try await reader.showSpokenText(cue.locator, followsText: true)
}
```

## Custom view controls

```swift
BookReaderView(reader: reader, pageTurnGesture: .disabled)
    .textMagnification(fontSizeRange: 12...40)
    .selectionMenuActions([
        ReaderSelectionMenuAction(id: "read-aloud", title: "Read from here", systemImage: "speaker.wave.2") { selection in
            reader.speech.start(from: selection.locator)
        }
    ])
    .onDecorationTap { event in
        // Find the host annotation by event.id and present its editor.
    }
    .fixedPageOverlay { page in
        Text("Page \(page.pageIndex + 1)")
            .position(x: page.imageFrame.midX, y: page.imageFrame.minY + 20)
    }
```

`selectionMenuActions` adds actions to the native WebKit and PDFKit text menus
on iOS, macOS, and visionOS. On iOS and visionOS, these actions appear before
the standard editing group. System actions remain available. Each action receives
the selection captured when the menu was built, so menu dismissal cannot change
its target. The host supplies localized titles and owns any asynchronous work.
The existing `selectionActions` modifier remains available for optional SwiftUI
overlay controls.

`onDecorationTap` reports a tapped mark. User highlights consume reflow page taps
and links; where highlights overlap, the last applied user mark receives the tap.
Search and speech marks do not block page controls. Highlight spans also support
keyboard activation. PDF page gestures skip host highlight annotations.

WebKit selection text and background colors follow the reader theme. Native iOS
selection handles also adapt to that theme. Opaque hex decoration backgrounds
without a text color get the higher-contrast black or white foreground. Explicit
text colors remain under host control. PDFKit retains document text and native
selection rendering. Automatic page
swipes are disabled during selection, scrolling mode, and VoiceOver. Explicit
`.swipe` enables swipes in scrolling mode; `.disabled` leaves page turning to the app.

`Configuration.configureWebView` and the view's `configurePDFView` modifier allow
native setup. Preserve BookKit's delegates and scripts. Custom parsers can be
passed directly in `Configuration.parserRegistry`.

## Trusted scripts

Trusted host scripts run in WebKit's isolated client content world:

```swift
let plugin = ReflowScriptPlugin(
    identifier: "com.example.reader.speech",
    source: """
    window.BookKit.registerCommand('speech.focus', payload => {
      document.getElementById(payload.anchor)?.scrollIntoView();
      return { focused: payload.anchor };
    });
    """
)

let reader = try await BookReader.open(
    from: fileURL,
    configuration: .init(plugins: [plugin])
)

let result = try await reader.callBridgeCommand(
    "speech.focus",
    payload: .object(["anchor": .string("paragraph-12")])
)
```

See [bridge extensions](BRIDGE_EXTENSIONS.md) for hooks and script contracts.

## Parsing without a reader

Use the parser-only entry point when no reading session is needed:

```swift
let book = try await Book.open(from: fileURL)
let fromData = try await Book.open(
    source: .data(payload, fileName: "novel.epub")
)
```

The normalized model contains metadata, reading order, assets, navigation,
presentation hints, diagnostics, and stable identifiers.

`ParserRegistry` and `BookParser` remain available for overriding recognized
format parsers. Fixed-page/PDF adapters and specialized views remain advanced
surfaces for hosts that intentionally replace the default presentation.
`Book.open` passes checked bytes and the original source to
`parse(loadedData:source:options:)`. The default method calls `parse(source:options:)`
with in-memory data. A parser can override it when relative resources need the
original source URL.

## Diagnostics

Malformed or protected content throws `BookError`. Recoverable parser issues are
reported through `Book.diagnostics`. Presentation, storage, and speech errors are
also available through `reader.lastError` and the event stream.

### Reader tap controls

`BookReaderView(reader:onCenterTap:)` turns pages from the left and right quarters
in paginated content. The callback lets the host show or hide its controls.
Reflow taps on links, form controls, or selected text keep their normal behavior.
Scroll mode keeps native vertical scrolling. In paginated mode the reader uses
one gesture at a time for each swipe.

### Page layout and transitions

`ReaderPreferences.pageColumns` accepts `.single` or `.automatic`.
Automatic uses two columns when each column can hold at least 16 em
and 280 points of text. Narrow windows use one column. Use
`PageColumns.fitsSpread(viewportWidth:fontSize:pageMargin:)` to check the
same limits before you place paginated text across a fold. Include half
the fold width in the minimum page margin. On iPhone Duo the reader keeps
the column gap clear of a centered vertical fold.

For bitmap pages, set `reader.showsSpread` to show pairs. A turn moves beyond
both visible pages in reading order. A single cover stays on one side of a
fold. PDF uses its own layout.

`ReaderPreferences.pageTransition` accepts `.none`, `.slide`, or `.curl`.
With Slide on iOS, left-to-right paginated text follows the finger inside
a chapter. UIKit stops at a full page. A swipe that starts at a chapter edge
can open the next or previous chapter. Taps and chapter changes slide the old
view away as the new page appears. Right-to-left books use the reader's
direction-aware commands after the swipe. VoiceOver keeps explicit controls.

Page Curl uses the Core Image page-curl-with-shadow filter on Metal for
460 ms after a tap or completed swipe. Backward turns play the incoming
sheet in reverse. Slide on macOS and tvOS uses the same snapshot surface
for 240 ms. PDF and bitmap views keep their own presentation.

Reduce Motion and continuous scrolling disable these effects. Restoring a
position, searching, changing preferences, and resizing do not animate. A new
turn can interrupt an animation; input received during snapshot capture and
navigation is coalesced. WebKit image snapshots are limited to about two million pixels each
and a 750 ms wait. If the view is hidden, Metal is unavailable, or a snapshot
fails, navigation completes without animation. Snapshots and display updates
are released when the turn ends, the view detaches, or the session closes.

Saved preferences without the new fields use a single column and Slide.
An explicit `.none` value remains disabled.
The host can pass both values to `ReaderPreferences` and apply them with
`reader.setPreferences(_:)`.

### Host fonts

`Typography.fallbackFontFamilies` supplies ordered fallback families after
`fontFamily`. Saved typography without this field reads an empty fallback list.
Names are escaped as CSS strings; CSS generic families remain unquoted.

Before opening a reader, set `Configuration.configureWebViewConfiguration` to
install a trusted `WKURLSchemeHandler` for host-owned font resources. Keep the
reader's existing network, script, and navigation policies. Supply `@font-face`
rules with the host theme's `customCSS`; keep file access restricted to fonts
that the host has validated. The bridge updates page measurements after fonts
load. Fixed-page and PDF text remain part of their source files.

`textMagnification(fontSizeRange:)` maps a pinch to the saved typography size in reflowable content. Native page zoom is disabled on that surface; fixed layouts retain page zoom. Text size changes continuously during the pinch, without whole-point rounding. Updates run in order and keep only the latest pending size while rendering is busy. The range is supplied by the host.

System speech reports `speechLanguageUnavailable` and `speechVoiceUnavailable` as distinct `BookError` cases. Hosts can show localized recovery text without matching technical error strings.

### Embedded image taps

Use `BookReaderView(reader: reader).onImageTap { asset in ... }` to present host image UI.
The callback supplies the book-owned image asset and embedded bytes. It applies to
unlinked images in HTML content. Linked images retain link policy, and selection
keeps priority. Without the callback, taps keep the default page/control behavior.
PDF and comic pages retain their native page zoom.

The reflow viewport disables browser
page scaling while this modifier is active, including publication viewport overrides.
Fixed-layout pages and host image viewers retain page zoom.
