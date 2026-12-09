#ifndef VEXUMI_TEXTURE_HOST_H_
#define VEXUMI_TEXTURE_HOST_H_

#include <flutter/flutter_engine.h>

namespace vexumi_win {

void AttachTextureHost(flutter::FlutterEngine* engine);
void DetachTextureHost();

}  // namespace vexumi_win

#endif  // VEXUMI_TEXTURE_HOST_H_
