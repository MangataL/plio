"""Extract hand-written release notes from CHANGELOG.md in the repository root."""
import os
from pathlib import Path
import re
import sys

from release import version_key


def changes(tag):
    text = Path("CHANGELOG.md").read_text(encoding="utf-8")
    # Editorial comments, including commented-out headings, stay out of releases.
    text = re.sub(r"<!--.*?-->", "", text, flags=re.DOTALL)
    sections = {}
    parts = re.split(r"^##[ \t]+(.*)$", text, flags=re.MULTILINE)
    for title, body in zip(parts[1::2], parts[2::2]):
        title = title.strip()
        if title != "Unreleased":
            try:
                version_key("v" + title)
            except ValueError:
                raise ValueError(
                    f"CHANGELOG.md 中的「## {title}」应使用不带 v 的版本号，功能分类请用三级标题"
                ) from None
        if title in sections:
            raise ValueError(f"CHANGELOG.md 中有重复的版本标题「## {title}」")
        sections[title] = body.strip()

    title = tag[1:]
    if "-" in tag and title not in sections:
        title = "Unreleased"
    if title not in sections:
        raise ValueError(f"CHANGELOG.md 缺少「## {title}」，无法发布 {tag}")
    body = sections[title]
    if not re.sub(r"^#{1,6}[ \t]+.*$", "", body, flags=re.MULTILINE).strip():
        raise ValueError(f"CHANGELOG.md 的「## {title}」缺少正文，无法发布 {tag}")
    return body


def generate(tag, previous):
    key = version_key(tag)
    if previous and version_key(previous) >= key:
        raise ValueError("Previous release must precede this version")
    parts = []
    if "-" in tag:
        parts.append("**这是预发布版本。** 体验前请先备份剪贴板数据。")
    parts.append(changes(tag))
    parts.append("""## 下载安装

- **macOS 26 及以上 · Apple 芯片** 下载 DMG，打开后将 Plio 拖入「应用程序」。应用未经 Apple 公证，首次安装需允许运行；从临时签名版本升级时需重新授予一次辅助功能权限，之后使用同一证书签名的版本更新可保留权限。
- **Windows 10 2004 及以上 · x64** 下载并运行 EXE，已包含 .NET 运行时。程序未签名，系统可能提示发布者未知。

可用 `SHA256SUMS.txt` 核对安装包的 SHA-256 校验值。""")
    if previous and os.environ.get("GITHUB_REPOSITORY"):
        server = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
        repo = os.environ["GITHUB_REPOSITORY"]
        parts.append(f"[查看完整变更]({server}/{repo}/compare/{previous}...{tag})")
    return "\n\n".join(parts)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit("Usage: generate-changelog.py TAG [PREVIOUS_TAG]")
    try:
        print(generate(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else ""))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
