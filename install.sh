#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
SKILL_ROOT="${HOME}/.dsh/skills/vibe-harness"
STAMP="$(date +%Y%m%d-%H%M%S)"
INSTALL_DSH="auto"

for arg in "$@"; do
  case "$arg" in
    --no-dsh) INSTALL_DSH="no" ;;
    --with-dsh) INSTALL_DSH="yes" ;;
    -h|--help)
      echo "用法：$0 [--no-dsh | --with-dsh]"
      echo "默认安装 vh；检测到 ~/.dsh 时同时同步可选的 DSH 技能。"
      exit 0
      ;;
    *)
      echo "未知参数：$arg" >&2
      exit 2
      ;;
  esac
done
if [ "$INSTALL_DSH" = "auto" ]; then
  if [ -d "$HOME/.dsh" ]; then INSTALL_DSH="yes"; else INSTALL_DSH="no"; fi
fi

mkdir -p "$BIN_DIR"
chmod +x "$HERE/vh"

for name in vh vibe-harness; do
  target="$BIN_DIR/$name"
  if [ -e "$target" ] && [ ! -L "$target" ]; then
    mv "$target" "$target.backup-$STAMP"
    echo "已备份原文件：$target → $target.backup-$STAMP"
  fi
  ln -sfn "$HERE/vh" "$target"
done

if [ "$INSTALL_DSH" = "yes" ]; then
  mkdir -p "$SKILL_ROOT"
  if [ -f "$SKILL_ROOT/SKILL.md" ] && ! grep -q '^name: vibe-harness$' "$SKILL_ROOT/SKILL.md" 2>/dev/null; then
    cp "$SKILL_ROOT/SKILL.md" "$SKILL_ROOT/SKILL.md.backup-$STAMP"
    echo "已备份原有同名技能：$SKILL_ROOT/SKILL.md.backup-$STAMP"
  fi
  install -m 0644 "$HERE/dsh-skill/vibe-harness/SKILL.md" "$SKILL_ROOT/SKILL.md"
fi

echo "已安装："
echo "  $BIN_DIR/vh → $HERE/vh"
echo "  $BIN_DIR/vibe-harness → $HERE/vh"
if [ "$INSTALL_DSH" = "yes" ]; then
  echo "  $SKILL_ROOT/SKILL.md（可选的 DSH 技能）"
else
  echo "  已跳过 DSH 技能；vh 和项目适配器照常可用。"
fi
echo
echo "检查："
"$HERE/vh" --version
if command -v vh >/dev/null 2>&1; then
  echo "  vh → $(command -v vh)"
else
  echo "  WARN: 当前 shell 的 PATH 还没有包含 $BIN_DIR"
fi
