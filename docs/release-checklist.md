# Release checklist

Repeat this for every TestFlight build, before uploading. It takes about 20 minutes.

## 1. Tests and builds

- [ ] `swift test` in `Packages/TeapotCore` is green.
- [ ] `xcodegen generate` before each build. Run one `xcodebuild` at a time.
- [ ] Build macOS Debug and Release.
- [ ] Build iOS Simulator Debug, then run it on an iPhone and an iPad simulator.
- [ ] Build generic iOS Release with `CODE_SIGNING_ALLOWED=NO`.
- [ ] Release binaries contain no debug hooks. `strings` finds none of these:
  - `TeapotSnapshot`, `DebugSnapshot`, `TeapotImportBase64`, `JSContextGroupSetExecutionTimeLimit`;
  - `DebugDemoRepo`, `TeapotStartMock`, `TeapotRunAll`, `TeapotDemoSchedules`;
  - `TeapotFoldDemo`, `TeapotFoldDelay`, `TeapotSceneStyle`, `TeapotInlineVariable`, `TeapotAddVariable`, `TeapotSampleEnvironment`, `TeapotShowSettings`, `TeapotOpenPath`, `TeapotOpenEnv`, `TeapotResponseRaw`, `TeapotDataTab`, `TeapotWholeFile`, `TeapotTestsTab`, `TeapotAddTestDemo`, `TeapotVariablePopover`, `TeapotOpenRequest`, `TeapotMarkupPreview`, `TeapotOIDCIssuer`, `TeapotSoakCount`, `footprintMB`, `TeapotShowRequestTab`, `TeapotStartSheet`, `TeapotM13Demo`, `TeapotCRLF`, `TeapotM13Check`, `M13CHECK`;
  - `DebugMirror`, `TeapotSidebarDemo`, `TeapotRegression`, `TeapotTreeDemo`.
- [ ] `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` are the ones you mean to ship.

## 2. Automated regression pass (Debug builds)

`-TeapotRegression fresh` opens a fresh copy of the samples in the app container's tmp folder. Your own folders and bookmarks are not touched. It then drives the app from inside and logs `TPREG` lines:

1. Collections load. There must be no load errors and no hidden specs.
2. Every file, collection and tag is expanded and collapsed, twice.
3. Every request and every operation is selected.
4. The mock server starts and a few requests are sent to it.
5. The window is resized small, then large (macOS).
6. Variables, Schedules, Cookie Jar, Network Settings and Source Control open (Source Control is macOS only).
7. A cURL command is pasted into Import.
8. The tree is linked (`TPREG tree specs=… linked= drift= unused=`), and `.teapot/collections.json` is not written by opening the folder.

`-TeapotRegression keep` reuses the copy from the previous launch. Use it for the relaunch check.

`-TeapotRegression tree` attaches the Kettle Fleet spec to its folder, starts the mock and opens a linked request with the Docs panel, for screenshots. `-TeapotTreeDemo unused|drift|addToFile|findOpenAPI|newSpec|variable` shows the other states (`newSpec`: a spec saved twice into a folder without requests, logs `attach twice ok`; `variable`: `{{baseUrl}}` not set in `local`, with `-TeapotVariablePopover baseUrl`).

`-TeapotRegression open` only opens the copy on `auth.http`, for screenshots. Add `-AppleShowScrollBars Always` (or `WhenScrolling`) to try both scroller styles for this app only; the system setting is not changed.

```sh
# macOS (Debug build)
"…/Debug/418 Teapot.app/Contents/MacOS/418 Teapot" -TeapotRegression fresh -TeapotDemoSecrets YES 2>&1 | grep TPREG
# then twice:  -TeapotRegression keep
# iOS Simulator
xcrun simctl launch --console <udid> dev.sagan.teapot -TeapotRegression fresh -TeapotDemoSecrets YES | grep TPREG
```

Pass when:

- [ ] There are no `FAIL` lines.
- [ ] `collections=2 loaded=2 hidden=0`, on the first launch and on both relaunches.
- [ ] `tree specs=kettle.openapi.json→/,teashop.openapi.yaml→/ linked=9 drift=3 unused=9`.
- [ ] `GET /kettles → 200`, `GET /teas → 200` and the `mock.http` request answer.
- [ ] The run ends with `done`.

### Memory

`-TeapotRegression soak` sends `mock.http` to the mock server until 500 requests have gone out, and logs the footprint every 60 requests. The app then stays open so `leaks` can run against it.

```sh
"…/Debug/418 Teapot.app/Contents/MacOS/418 Teapot" -TeapotRegression soak 2>&1 | grep TPREG &
# after "TPREG done":
leaks <pid> | grep "leaks for"
```

- [ ] `0 leaks for 0 total leaked bytes`.
- [ ] The footprint levels off after the first ~150 requests instead of growing with every round.
- [ ] Release build, Samples open, 10 s after launch: `footprint <pid>` under 80 MB on macOS. About 20 s after launch AppKit adds ~20 MB (the window snapshot for state restoration), which is expected.

## 3. Look at it (each platform)

### macOS

- [ ] The sidebar outline after the pass:
  - every chevron sits on its own file, collection or tag;
  - tags are indented under their collection;
  - no rows overlap.
- [ ] The editor and response fill the window at any size, with no centred band.
- [ ] The gutter's separator line starts at line 1. Nothing is drawn through the URL bar or the Request/Data tabs.
- [ ] Response pane: the status row sits at the top, under the toolbar, at every window size and on every tab. The tabs never collapse into a popup. Body, Headers and Cookies keep their places. Empty tabs are greyed with a tooltip. Tabs that don't fit go under "»", and the selected tab is always visible. ⌥⌘R switches between Tabs and Raw.
- [ ] Selecting a request row shows only that request (real line numbers, ▶ runs, edits leave the rest of the file untouched). Whole File / Focus Request (⌃⌘L) switches views. ⌃⌘↓ / ⌃⌘↑ go to the next / previous request. ⇧⌘↩ on a focused request switches to the whole file and runs it. There is no ▶▶ in the toolbar: Run All sits next to the file in the editor header and on the file row (hover or selection). The row button runs the file without changing the selection.
- [ ] Selected sidebar rows: the `{ }` icon, method labels and counts stay readable on the accent selection, in Light and Dark, in active and inactive windows.
- [ ] Data tab: the variables the request uses, with value, source (env file path · env / Keychain / client.global set by … / dynamic / auth profile) and Add… for unresolved ones. Loop rows come above the variables, and the content is top-aligned.
- [ ] Tests tab (⌥⌘3): the request's `client.test` names show before any run, with Ln jump. After a run there is a summary bar and the failed tests are expanded (expected/actual), with the console when something failed. Add Test (status, time, header, JSON path exists/equals/type, body contains, save to variable) patches the handler or adds a `> {% %}` after the request, and nothing else changes. Right-click a JSON value or a header in the response for "Add Test…" / "Save to Variable…". Run All shows per-request results in the response's Tests tab.
- [ ] Dialogs: the caret is in the first field as soon as the dialog appears (Add Environment, Add Variable / Add… for an unresolved one, where a prefilled name puts the caret in the value, Add all…, Add from URL, Cookie, Import file name, Save to Variable). Return confirms when the input is valid and Esc cancels. On the iPad, check this with a hardware keyboard: typing goes in without tapping the field.
- [ ] Variable popover: a click (Mac) or tap (iPad; a sheet on iPhone) on any `{{token}}` in the editor, the URL bar or the Data tab's Name column shows the value (masked secrets with Show, Copy, Show All), the source (env file path · env / Keychain / client.global with Go to and Re-run / dynamic example / auth profile), the value in every environment where it is defined, and a JWT's expiry. Edit writes to the source. An unresolved token gets the Add form with the caret in the value. A drag still selects, a long press still selects on the iPad, and hovering on the Mac shows the masked value.
- [ ] HTTP Files "+" (header; on the iPad also the sidebar's bottom bar) offers New Request… (⌘T: into the selected file, Scratch or a new file; a pasted cURL fills it in), New HTTP File… (⌘N), New Folder… (then New HTTP File in it) and Paste cURL / Import…. Row menus offer Run All, New Request in This File, Add Request Below, Duplicate, Move to and Delete Request.
- [ ] Collections, HTTP Files and History collapse, and the state is remembered. Swiping or the context menu: History → Delete (Undo toast); request → Delete Request (only its block leaves the file; Undo or ⌘Z restores it); file → Move to Trash… (confirmation, Undo); URL or listed collection → Remove Collection (Undo); discovered spec → Hide (neutral) / Move Spec File to Trash… (confirmation, Undo). On the Mac the Delete key works on the selected row.
- [ ] Refresh (⌘R, context menu, swipe) on a collection added by URL: a conditional GET (ETag / Last-Modified). The copy is cached in `.teapot/cache/`; on failure the last copy stays with an orange note. The subtitle shows "Updated … ago" or "3 operations added, 1 removed". "+" ▸ Refresh All Collections works. Settings ▸ Requests ▸ "Refresh collections added by URL when a folder opens" off → the cached copy is used until Refresh.
- [ ] Templates: with no folder open, Browse Templates opens them read-only (the editor does not type; the bar offers Copy to Folder…). Under an opened folder the Templates section is collapsed; × hides it, and View ▸ Show Templates and the Settings toggle bring it back. A click shows a template; Use in This Folder copies it (`name 2.http` on a collision) and adds only the missing environments, then Undo removes both. After updating from 1.0 with edited samples, the "Save Edited Samples…" banner appears once.
- [ ] HTML / XML bodies: mock.http ▸ "A teapot page": Pretty indents it with colours, while `pre`, `script` and `style` stay as received; Pretty off shows the raw text highlighted. Preview shows the page; the script did not run and nothing loaded; a link click does nothing, and ⌘-click asks first. A SOAP or XML body is formatted; an SVG body has a Preview. Bodies over 2 MB offer Format Anyway. A form-urlencoded body shows as a table. ⌘F finds text in the body.
- [ ] Settings ▸ Appearance: Light and Dark switch every open window, sheet and Settings at once, and the choice survives a relaunch. Check the editor colours, the JSON viewer, the timeline and the mock log. Try it with `-appearance dark` / `light` as a launch argument, not by changing the system setting.
- [ ] With scroll bars set to Always (`-AppleShowScrollBars Always`), the Collections "+" and the counts sit left of the scroller, and "+" can be clicked.
- [ ] Import (⇧⌘I):
  - the content starts at the top and cURL is selected;
  - ⌘V with a Postman, HAR, cURL or OpenAPI text shows a "Detected: …" line.
- [ ] Relaunch: collections are back.
  - If a spec was removed from the sidebar, the "N specs removed from the sidebar – Show" row brings it back.

### iPad (regular width)

- [ ] Sidebar, editor and response. Tools open as sheets.

### iPhone (compact)

- [ ] Files → request card → Send.
- [ ] The collections list.
- [ ] Paste cURL.

## 4. Known, not blocking

- macOS logs "Application performed a reentrant operation in its NSTableView delegate" while sidebar rows are expanded.
  - The backtrace is entirely inside SwiftUI's `OutlineListCoordinator.diffRows` and AppKit's row-height cache; none of our code is on the stack.
  - It happens with rows of equal height too.
  - It is not known to cause the 1.0 (2) scrambling. That was fixed by giving every outline row a unique id and drawing the chevrons ourselves.
  - Still look at the outline (section 3), and re-check the warning on every new macOS SDK.
