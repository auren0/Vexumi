# Third-Party Licenses & Notices

Vexumi links dynamically against LGPL-licensed multimedia libraries and MIT/BSD-licensed components:

1. **FFmpeg (LGPL v2.1+ shared build)**
   - Built with `--disable-libx264 --disable-libx265` (no GPL components enabled).
   - Linked dynamically (`avcodec`, `avformat`, `avfilter`, `avutil`, `swscale`, `swresample`).
   - Full FFmpeg LGPL license text is bundled in `native/third_party/ffmpeg/*/LICENSE.txt` and copied alongside distributed binaries.

2. **Cisco OpenH264** (included in LGPL FFmpeg shared build when available)
   - BSD 2-Clause License.

3. **Platform Hardware / OS Codecs**
   - Windows Media Foundation (`h264_mf`), NVIDIA NVENC (`h264_nvenc`), Intel QSV (`h264_qsv`), AMD AMF (`h264_amf`), Apple VideoToolbox, Android MediaCodec.

4. **nlohmann/json**
   - MIT License (`native/third_party/nlohmann/json.hpp`).
