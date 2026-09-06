#!/usr/bin/env bash
# SpaceMover 一键发布脚本（无 gh CLI，纯 curl + git + python3）
# 用法: export TOKEN='ghp_xxx'; bash scripts/publish.sh
set -euo pipefail

if [ -z "${TOKEN:-}" ]; then
  echo "❌ 请先 export TOKEN='ghp_你的token' 再运行本脚本"
  exit 1
fi

# 切到源码根目录（脚本位于 源码/scripts/）
SRC_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$SRC_DIR"
echo "▶ 工作目录: $SRC_DIR"

# 1) 解析 GitHub 用户名
OWNER=$(curl -s -H "Authorization: Bearer $TOKEN" https://api.github.com/user \
  | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('login',''))")
if [ -z "$OWNER" ]; then echo "❌ 无法解析 owner（token 可能无效）"; exit 1; fi
echo "▶ OWNER=$OWNER"

# 2) README 占位替换
sed -i '' "s/OWNER/$OWNER/g" README.md

# 3) 生成 README 用的 256px 图标
sips -s format png --resampleHeightWidth 256 256 Resources/AppIcon.icns --out app-icon.png >/dev/null 2>&1 || echo "⚠️ 图标生成跳过"

# 4) 隐私身份（仅本仓库，noreply）
git config user.email "banqiu@users.noreply.github.com"
git config user.name "banqiu"

# 5) 白名单：移除图标中间产物（之前误入库的）
git rm --cached -r --quiet Resources/AppIcon.iconset Resources/AppIcon_1024*.png 2>/dev/null || true

# 6) 暂存（.gitignore 自动排除 build/staging/*.dmg/iconset/1024）
git add -A

# 7) 修正初始提交（含 README/LICENSE/脚本 + reset author 为 noreply）
if git diff --cached --quiet; then
  echo "▶ 无新变更，直接重写作者"
  git commit --amend --reset-author --no-edit >/dev/null 2>&1 || true
else
  git commit --amend --reset-author -m "chore: SpaceMover 1.1.1 初始提交（源码 + README/LICENSE + 发布脚本）"
fi

# 8) 白名单核对（必须无 build/ staging/ .dmg / iconset / 1024 / 本地路径）
if git ls-files | grep -E "build/|staging/|\.dmg$|AppIcon.iconset|AppIcon_1024|/Users/"; then
  echo "⚠️ 白名单违规，已中止（请检查 .gitignore）"
  exit 1
fi
echo "✅ 白名单 OK"

# 9) 建仓（public；已存在则忽略错误）
curl -s -H "Authorization: Bearer $TOKEN" -X POST https://api.github.com/user/repos \
  -d '{"name":"SpaceMover","public":true,"auto_init":false}' >/dev/null 2>&1 || true

# 10) push（带 token，随后剥离）
git remote remove origin 2>/dev/null || true
git remote add origin "https://$TOKEN@github.com/$OWNER/SpaceMover.git"
git push -u origin main
git remote set-url origin "https://github.com/$OWNER/SpaceMover.git"
echo "✅ 仓库已推送（token 已剥离）"

# 11) 打 release + 上传 DMG + 设中文 About
python3 scripts/publish_release.py \
  --repo "$OWNER/SpaceMover" \
  --tag v1.1.1 --name "v1.1.1" \
  --dmgs "../产物/12-SpaceMover-1.1.1-universal.dmg" \
  --notes "SpaceMover 1.1.1：空间迁移器，支持单/批量反迁移（迁回）、引用安全闸、软链保引用。" \
  --description "macOS 原生空间迁移工具：迁移目录并留软链保持引用，支持探查排序、引用安全闸、单/批量反迁移迁回。" \
  --homepage "https://github.com/$OWNER/SpaceMover/releases"

echo ""
echo "🎉 完成！"
echo "   仓库:   https://github.com/$OWNER/SpaceMover"
echo "   Releases: https://github.com/$OWNER/SpaceMover/releases"
