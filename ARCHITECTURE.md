# How frames move

Consider dragging a window across a page of text. The pixels inside the window mostly move together. The area it uncovers needs new information, while much of the page stays still. Black Remote uses that distinction to decide what to send and when to fall back to full-frame video.

## 1. Capture and identify changes

[Server.swift](Sources/Host/Server.swift) coordinates capture, encoding, input and acknowledgements. [SourceChange.swift](Sources/Core/SourceChange.swift) records short-lived hints from interactions such as drags and scrolling. These hints narrow the search. Pixel comparisons establish which pixels can actually be reused.

[MediaRegionSearch.swift](Sources/Core/MediaRegionSearch.swift) and [MediaRegionMask.swift](Sources/Core/MediaRegionMask.swift) look for movement and remaining differences. [ScreenDetail.swift](Sources/Core/ScreenDetail.swift) helps distinguish changes in fine detail from larger motion.

## 2. Choose a representation

| Scene | Candidate | Reason |
| --- | --- | --- |
| Small edit, caret or clock | A compact list of changed rectangles | Most pixels already exist on the receiver |
| Scrolling document | A translated rectangle plus exposed strips and corrections | The client can reuse known content at new coordinates |
| Sustained motion in part of the screen | A separately encoded video region | Video compression can win when literal patches become expensive |
| Broad change, missing reference or failed comparison | Full-frame hardware video | Establish a usable picture without relying on a missing patch |

These are candidates. [MediaRegionChannel.swift](Sources/Core/MediaRegionChannel.swift) arbitrates alongside VideoToolbox. [MediaRegionPolicy.swift](Sources/Core/MediaRegionPolicy.swift) compares payload sizes and limits work spent on patches. The patch path supports raw data, LZ4 and LZFSE.

A reference has an epoch and an ID. A patch referring to one reference must never be applied to a different frame just because it was displayed most recently. [MediaRegions.swift](Sources/Core/MediaRegions.swift) validates geometry and the decompressed size before composition. [MediaRegionVideo.swift](Sources/Core/MediaRegionVideo.swift) manages the separate region codec.

## 3. Send with a recovery path

[Transport.swift](Sources/Core/Transport.swift) handles the authenticated control and video connections. The peers can negotiate an encrypted datagram path for media. [MediaFlow.swift](Sources/Core/MediaFlow.swift) tracks delivery, reference recovery and fallback. [MediaPackets.swift](Sources/Core/MediaPackets.swift) handles authenticated packets, replay checks and frame assembly.

The feedback loop uses acknowledgements, timing and outstanding bytes to adjust what enters the pipeline. A low packet count alone says little about the experience. Compare frame age, presentation gaps and the time from an input to its visible effect.

## 4. Display and control

[Viewer.swift](Sources/Client/Viewer.swift) coordinates decoding, presentation and changes of Space. [WindowMotion.swift](Sources/Client/WindowMotion.swift) and [DragRenderer.swift](Sources/Client/DragRenderer.swift) use confirmed window movement to reduce visible lag. [ScrollField.swift](Sources/Client/ScrollField.swift) tracks scroll movement. Local rendering decisions do not change the canonical decoding reference.

[ClientApp.swift](Sources/Client/ClientApp.swift) collects events only in the viewer context. [Input.swift](Sources/Host/Input.swift) translates those events on the host. Trackpad gestures carry phases, two axes and momentum. On lock, ownership changes invalidate old input and the viewer clears its image. Network connectivity alone does not authorize desktop input.

## Source scope

This edition contains the runtime, Metal shaders, transition helper, audio bridge, build tools and regression checks. It uses Keychain pairing and configurable private addresses. Machine-specific packaging, development credentials, recorded desktops, operator scripts and experimental external codec comparisons are excluded.
