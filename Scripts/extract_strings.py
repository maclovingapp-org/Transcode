#!/usr/bin/env python3
"""Collects user-facing string literals from the app's SwiftUI code into Localizable.xcstrings (English base).
Xcode keeps the catalog in sync when building in the IDE; this seeds it for command-line builds.
Interpolated strings are converted to catalog format specifiers (%@ / %lld)."""
import json, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Transcode")
OUT = os.path.join(SRC, "Resources", "Localizable.xcstrings")
CALLS = r'(?:Text|Label|Button|Toggle|Section|Picker|LabeledContent|Tab|TextField|ColorPicker|DetailRow|SectionLabel|StatusLabel|ContentUnavailableView|Menu|DatePicker|Stepper|help|navigationTitle|confirmationDialog|alert|String\(localized:|LocalizedStringResource|formLabel|banner|step|allowed|never|stepRow|icon|tweak|group|row)'
pattern = re.compile(CALLS + r'\s*\(\s*(?:label:\s*|title:\s*)?"((?:[^"\\]|\\.)*)"')

def to_key(s):
    # \(expr) → %@ (Xcode would pick %lld for integers; %@ is safe for review/translation).
    return re.sub(r'\\\((?:[^()]|\([^()]*\))*\)', '%@', s).replace('\\"', '"')

keys = set()
for dirpath, _, files in os.walk(SRC):
    for f in files:
        if f.endswith(".swift"):
            text = open(os.path.join(dirpath, f), encoding="utf-8").read()
            for m in pattern.finditer(text):
                k = to_key(m.group(1))
                if k.strip() and not k.startswith(("SF ", "x-apple")) and not re.fullmatch(r'[%@\s\-·×:./]*', k):
                    keys.add(k)

catalog = {"sourceLanguage": "en", "version": "1.0", "strings": {}}
if os.path.exists(OUT):
    catalog = json.load(open(OUT, encoding="utf-8"))
for k in sorted(keys):
    catalog["strings"].setdefault(k, {})
json.dump(catalog, open(OUT, "w", encoding="utf-8"), ensure_ascii=False, indent=2, sort_keys=True)
print(f"{len(catalog['strings'])} strings → {os.path.relpath(OUT, ROOT)}")
