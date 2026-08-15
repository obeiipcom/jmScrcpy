#!/bin/bash
# 一键构建 hokit-capture（无需打开 DevEco Studio GUI）
# 用法：./build-hap.sh [clean]
set -e
cd "$(dirname "$0")"

DEVECO="$HOME/devtools/deveco"
if [ ! -d "$DEVECO" ]; then
  echo "错误：未找到 DevEco 工具链（$DEVECO，需从 DevEco Studio 备份 sdk+tools）" >&2
  exit 1
fi

export DEVECO_SDK_HOME="$DEVECO/sdk"
export PATH="$DEVECO/tools/node/bin:$PATH"
export NODE_HOME="$DEVECO/tools/node"
unset NODE_OPTIONS  # 清除 --use-bundled-ca 等干扰 hvigor worker 的变量

if [ "$1" = "clean" ]; then
  rm -rf entry/build entry/.cxx
fi

"$DEVECO/tools/hvigor/bin/hvigorw" assembleHap --mode module -p product=default

HAP="entry/build/default/outputs/default/entry-default-unsigned.hap"
echo ""
echo "✅ 构建完成：$HAP"
unzip -l "$HAP" | grep -E "libs/|ets/|Name"
