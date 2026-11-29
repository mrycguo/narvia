#!/usr/bin/env python3
"""Keep the independent application identity intact when merging upstream."""
import json
import plistlib
from pathlib import Path
import sys
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
identity = json.loads((ROOT / 'docs/narvia/release-contract.json').read_text())['identity']
bundle = identity['bundleId']
name = identity['displayName']
scheme = identity['urlScheme']
key = identity['updatePublicKey']
errors = []

def require(condition, message):
    if not condition:
        errors.append(message)

def text(path):
    return (ROOT / path).read_text()

require(f'PRODUCT_BUNDLE_IDENTIFIER = {bundle}' in text('macos/Runner/Configs/AppInfo.xcconfig'), 'macOS bundle identifier differs from release contract')
require(f'PRODUCT_NAME = {name}' in text('macos/Runner/Configs/AppInfo.xcconfig'), 'macOS product name differs from release contract')
for platform in ('ios', 'tvos'):
    require(f'PRODUCT_BUNDLE_IDENTIFIER = {bundle};' in text(f'{platform}/Runner.xcodeproj/project.pbxproj'), f'{platform} bundle identifier differs from release contract')
for platform in ('ios', 'macos', 'tvos'):
    info = plistlib.loads((ROOT / f'{platform}/Runner/Info.plist').read_bytes())
    registered = [value for row in info.get('CFBundleURLTypes', []) for value in row.get('CFBundleURLSchemes', [])]
    require(scheme in registered and 'plezy' not in registered, f'{platform} must register only the independent application scheme')
info = plistlib.loads((ROOT / 'macos/Runner/Info.plist').read_bytes())
require(info.get('SUPublicEDKey') == key, 'macOS updater key differs from release contract')
require(info.get('SUFeedURL') == 'https://github.com/mrycguo/narvia/releases/latest/download/appcast.xml', 'macOS updater feed must belong to Narvia')
require(key in text('windows/runner/Runner.rc'), 'Windows updater key differs from release contract')
require(identity['windowsInstallerGuid'] in text('windows/build-installer.ps1'), 'Windows installer identity differs from release contract')
require(identity['windowsMsixIdentity'] in text('windows/build-msix.ps1'), 'MSIX identity differs from release contract')
require(identity['windowsPublisher'] in text('windows/build-msix.ps1'), 'MSIX publisher differs from release contract')
require(f'applicationId = "{bundle}"' in text('android/app/build.gradle.kts'), 'Android application id differs from release contract')
android = ET.fromstring(text('android/app/src/main/AndroidManifest.xml'))
ns = '{http://schemas.android.com/apk/res/android}'
require(android.find('application').get(ns + 'label') == name, 'Android launcher name differs from release contract')
schemes = [node.get(ns + 'scheme') for node in android.findall('.//data')]
require(scheme in schemes and 'plezy' not in schemes, 'Android must register only the independent application scheme')
generated_scheme = "static const scheme = " + repr(scheme) + ";"
require(generated_scheme in text('lib/services/deep_links/deep_link.dart'), 'Dart link generation must use the independent scheme')
for platform in ('linux', 'windows'):
    require('set(BINARY_NAME "narvia")' in text(f'{platform}/CMakeLists.txt'), f'{platform} executable name differs from packaging')
require(f'set(APPLICATION_ID "{bundle}")' in text('linux/CMakeLists.txt'), 'Linux application id differs from release contract')
require((ROOT / f'linux/packaging/{bundle}.desktop').is_file(), 'Independent Linux desktop entry is missing')
for path in ('tvos/Runner/Runner.entitlements', 'tvos/TopShelfExtension/TopShelfExtension.entitlements'):
    entitlements = plistlib.loads((ROOT / path).read_bytes())
    require('group.' + bundle in entitlements.get('com.apple.security.application-groups', []), f'{path} has the wrong shared container')
if errors:
    for error in errors:
        print('ERROR: ' + error, file=sys.stderr)
    raise SystemExit(1)
print('Narvia platform identities, updater ownership and URL schemes match the release contract.')
