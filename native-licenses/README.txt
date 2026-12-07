Island native video components

Island uses media_kit 1.2.6 and media_kit_video 2.0.1 (MIT), in addition
to the Flutter package notices in data/flutter_assets/NOTICES.Z.

Windows native binaries are supplied unmodified by media_kit_libs_windows_video
1.0.11. The pinned libmpv archive is mpv-dev-x86_64-20230924-git-652a1dd.7z.
Source, build recipes and dependency information:
https://github.com/media-kit/libmpv-win32-video-build/releases/tag/2023-09-24
https://github.com/media-kit/libmpv-win32-video-build
https://github.com/media-kit/libmpv-win32-video-build/tree/master/packages
https://github.com/mpv-player/mpv/tree/652a1dd
https://github.com/FFmpeg/FFmpeg/tree/ea3d24bbe3c58b171e55fe2151fc7ffaca3ab3d2

Windows ANGLE binaries are from:
https://github.com/alexmercerind/flutter-windows-ANGLE-OpenGL-ES/releases/tag/v1.0.1
https://github.com/google/angle

iOS native binaries are supplied unmodified by media_kit_libs_ios_video 1.1.4,
using libmpv-xcframeworks v0.6.0, ios-universal-video-default flavor.
Source, build recipes and dependency licenses:
https://github.com/media-kit/libmpv-darwin-build/tree/v0.6.0
https://github.com/media-kit/libmpv-darwin-build/releases/tag/v0.6.0

libmpv and FFmpeg use LGPL terms in these playback builds. See the attached
LGPL texts, the incorporated GPL text referenced by LGPLv3, and upstream
copyright and dependency notices. ANGLE uses the attached BSD-style license.
Island does not restrict modification or replacement of these LGPL libraries,
or reverse engineering necessary to debug modifications to those libraries.

These libraries are provided without warranty. Island user records and device
keys are not part of any source release.
