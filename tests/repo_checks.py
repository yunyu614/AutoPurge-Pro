#!/usr/bin/env python3
"""Check release metadata, WebUI structure and version consistency."""
import re
import sys
from collections import Counter
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ERRORS = []


def require(condition, message):
    if not condition:
        ERRORS.append(message)


class WebUIAudit(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = []
        self.tabs = []
        self.external_assets = []
        self.label_for = set()
        self.controls = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if "id" in attrs:
            self.ids.append(attrs["id"])
        classes = attrs.get("class", "").split()
        if tag == "button" and "tab" in classes:
            self.tabs.append(attrs.get("id", ""))
        if tag == "label" and "for" in attrs:
            self.label_for.add(attrs["for"])
        if tag in ("input", "select", "textarea") and attrs.get("type", "").lower() not in (
                "hidden", "button", "submit", "reset"):
            self.controls.append((tag, attrs))
        if tag in ("script", "link"):
            url = attrs.get("src") or attrs.get("href")
            if url and re.match(r"^(https?:)?//", url):
                self.external_assets.append(url)


def check_webui():
    html = (ROOT / "source/webroot/index.html").read_text(encoding="utf-8")
    audit = WebUIAudit()
    audit.feed(html)
    duplicates = [key for key, count in Counter(audit.ids).items() if count > 1]
    require(not duplicates, f"duplicate HTML IDs: {duplicates}")
    require(len(audit.tabs) == 4, f"expected four main navigation tabs, got {audit.tabs}")
    require(not audit.external_assets, f"external WebUI assets are not allowed: {audit.external_assets}")
    for tag, attrs in audit.controls:
        named = bool(attrs.get("aria-label") or attrs.get("aria-labelledby"))
        named = named or (attrs.get("id") and attrs["id"] in audit.label_for)
        require(named, f"{tag}#{attrs.get('id', '')} has no accessible name")
    css = (ROOT / "source/webroot/style.css").read_text(encoding="utf-8")
    require(".app-list > * { flex: 0 0 auto; }" in css,
            "list rows must keep the height of their content")
    app_js = (ROOT / "source/webroot/app.js").read_text(encoding="utf-8")
    require("hsl(${h % 360} 50% 32%)" in app_js,
            "generated app icons must keep at least 4.5:1 white-text contrast")
    icon_count = app_js.count('class="app-icon"')
    require(icon_count > 0 and app_js.count('class="app-icon" aria-hidden="true"') == icon_count,
            "decorative app icons must be hidden from assistive technology")


def _declarations(selector, css):
    pattern = re.compile(rf"(?m)^{re.escape(selector)}\s*\{{([^}}]*)\}}")
    match = pattern.search(css)
    if not match:
        return {}
    result = {}
    for key, value in re.findall(r"(--[\w-]+)\s*:\s*([^;]+);", match.group(1)):
        result[key] = value.strip()
    return result


def _rgb(value):
    value = value.strip()
    if value.startswith("#"):
        value = value[1:]
        if len(value) == 3:
            value = "".join(ch * 2 for ch in value)
        return (int(value[0:2], 16), int(value[2:4], 16), int(value[4:6], 16), 1.0)
    match = re.fullmatch(r"rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)", value)
    if not match:
        raise ValueError(f"unsupported color: {value}")
    return (float(match.group(1)), float(match.group(2)), float(match.group(3)),
            float(match.group(4)) if match.group(4) is not None else 1.0)


def _blend(fg, bg):
    return tuple(fg[i] * fg[3] + bg[i] * (1 - fg[3]) for i in range(3)) + (1.0,)


def _contrast(a, b):
    def luminance(rgb):
        channels = []
        for channel in rgb[:3]:
            value = channel / 255
            channels.append(value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4)
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    high, low = sorted((luminance(a), luminance(b)), reverse=True)
    return (high + 0.05) / (low + 0.05)


def check_accessibility():
    css = (ROOT / "source/webroot/style.css").read_text(encoding="utf-8")
    white = (255, 255, 255, 1.0)
    light = _declarations(":root", css)
    dark = dict(light)
    dark.update(_declarations(':root[data-theme="dark"]', css))
    themes = {"light": light, "dark": dark}
    for palette in ("sage", "lilac", "rose", "sand"):
        light_palette = dict(light)
        light_palette.update(_declarations(f':root[data-palette="{palette}"]', css))
        dark_palette = dict(dark)
        dark_palette.update(_declarations(f':root[data-theme="dark"][data-palette="{palette}"]', css))
        themes[f"light-{palette}"] = light_palette
        themes[f"dark-{palette}"] = dark_palette
    for name, tokens in themes.items():
        bg = _rgb(tokens["--bg"])
        card = _rgb(tokens["--card"])
        text3 = _rgb(tokens["--text-3"])
        text2 = _rgb(tokens["--text-2"])
        surfaces = {key: _rgb(tokens[key]) for key in ("--bg", "--card", "--card-2", "--fill")}
        for text_name, text in (("--text-2", text2), ("--text-3", text3)):
            for target_name, target in surfaces.items():
                require(_contrast(text, target) >= 4.5,
                        f"{name}: {text_name} on {target_name} is below 4.5:1")
        for target_name, target in (("bg", bg), ("card", card)):
            require(_contrast(_rgb(tokens["--accent-ink"]), target) >= 4.5,
                    f"{name}: --accent-ink on {target_name} is below 4.5:1")
        for semantic in ("--green", "--amber", "--red"):
            color = _rgb(tokens[semantic])
            soft_color = _rgb(tokens[semantic + "-soft"])
            targets = {key.lstrip("-"): value for key, value in surfaces.items()}
            for surface_name, surface in surfaces.items():
                targets[f"soft-{surface_name.lstrip('-')}"] = _blend(soft_color, surface)
            for target_name, target in targets.items():
                require(_contrast(color, target) >= 4.5,
                        f"{name}: {semantic} on {target_name} is below 4.5:1")
        require(_contrast(_rgb(tokens["--danger-bg"]), white) >= 4.5,
                f"{name}: --danger-bg with white text is below 4.5:1")
        for hero_token in ("--hero-a", "--hero-b"):
            hero = _rgb(tokens[hero_token])
            require(_contrast(white, hero) >= 4.5, f"{name}: {hero_token} with white text is below 4.5:1")
            require(_contrast(_rgb(tokens["--on-accent"]), hero) >= 4.5,
                    f"{name}: {hero_token} with --on-accent text is below 4.5:1")
            muted_text = _blend((255, 255, 255, 0.84), hero)
            require(_contrast(muted_text, hero) >= 4.5,
                    f"{name}: {hero_token} with 84% white text is below 4.5:1")
            marker_bg = _blend((5, 10, 22, 0.25), hero)
            require(_contrast(white, marker_bg) >= 4.5,
                    f"{name}: {hero_token} with the brand marker overlay is below 4.5:1")

    blocks = {
        ".top-logo": "var(--hero-a)",
        ".btn.primary": "var(--hero-a)",
        ".mine-mark": "var(--hero-a)",
        ".mine-link.primary-link": "var(--hero-a)",
        ".day-chip.active": "var(--hero-a)",
        ".btn.danger": "var(--danger-bg)",
    }
    for selector, token in blocks.items():
        match = re.search(rf"(?m)^{re.escape(selector)}\s*\{{([^}}]*)\}}", css)
        declaration = "background" if selector != ".day-chip.active" else "background"
        require(match is not None and token in match.group(1),
                f"{selector} must use an accessible {declaration} token {token}")
    sizes = {
        ".app-check": ("width", "44px"),
        ".btn.tiny": ("min-height", "44px"),
        ".rule-del": ("width", "44px"),
        ".dup-slot .app-check": ("width", "44px"),
        ".apk-pick-row .app-check": ("width", "44px"),
        ".switch": ("height", "44px"),
    }
    for selector, (prop, expected) in sizes.items():
        match = re.search(rf"(?m)^{re.escape(selector)}\s*\{{([^}}]*)\}}", css)
        require(match is not None and re.search(rf"{re.escape(prop)}\s*:\s*{re.escape(expected)}", match.group(1)),
                f"{selector} must keep a 44px touch target ({prop})")


def check_versions():
    prop = (ROOT / "source/module.prop").read_text(encoding="utf-8")
    version = re.search(r"^version=(.+)$", prop, re.MULTILINE)
    code = re.search(r"^versionCode=(\d+)$", prop, re.MULTILINE)
    require(version is not None and code is not None, "module.prop version/versionCode missing")
    if not version or not code:
        return
    version = version.group(1).strip()
    code = code.group(1)
    require(version.startswith("v") and version[1:], version)
    plain = version[1:]
    require("updateJson=https://modules.kernelsu.org/api/v1/modules/Clear_Rubbish/update.json" in prop,
            "module.prop KernelSU update endpoint")
    html = (ROOT / "source/webroot/index.html").read_text(encoding="utf-8")
    for element_id in ("topVersion", "mineVersion", "aboutVersion"):
        require(f'id="{element_id}">{version}<' in html, f"{element_id} must show {version}")
    require(f"style.css?v={code}" in html and f"app.js?v={code}" in html,
            "WebUI cache-busting query must match versionCode")
    require(f'#define VERSION "{plain}"' in
            (ROOT / "source/engine/autopurge_scan.c").read_text(encoding="utf-8"),
            "engine VERSION must match module.prop")
    install = (ROOT / "source/install.sh").read_text(encoding="utf-8")
    require(f"AutoPurge Pro {version}" in install, "install.sh version header")
    require(f'ui_print "   AutoPurge Pro {version}"' in install, "install.sh banner version")
    require(f"AutoPurge Pro {version}" in
            (ROOT / "source/bin/interval_daemon.sh").read_text(encoding="utf-8"),
            "interval_daemon.sh version header")
    require(f"当前版本是 **{version}**" in (ROOT / "README.md").read_text(encoding="utf-8"),
            "README version")
    changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
    require(f"当前发布基线：**{version} · VersionCode {code}" in changelog,
            "CHANGELOG release baseline")
    require(re.search(rf"^## {re.escape(version)}$", changelog, re.MULTILINE) is not None,
            f"CHANGELOG has no section for {version}")
    require(f"**AutoPurge Pro {version} (versionCode {code})**" in
            (ROOT / "source/CHANGELOG.md").read_text(encoding="utf-8"),
            "source/CHANGELOG.md baseline")
    require(f"本文以 {version}（VersionCode {code}）" in
            (ROOT / "docs/REPOSITORY_STRUCTURE.md").read_text(encoding="utf-8"),
            "repository structure version baseline")
    svg = (ROOT / "assets/readme/autopurge-hero.svg").read_text(encoding="utf-8")
    require(f"VERSION {plain}" in svg and f"version {plain}" in svg, "README hero version")


def main():
    check_webui()
    check_accessibility()
    check_versions()
    if ERRORS:
        for error in ERRORS:
            print(f"ERROR: {error}", file=sys.stderr)
        return 1
    print("repository metadata, WebUI structure and version checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
