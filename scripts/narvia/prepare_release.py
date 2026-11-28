#!/usr/bin/env python3
"""Validate a complete Narvia distribution before GitHub draft release creation."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import xml.etree.ElementTree as ET

ROOT=Path(__file__).resolve().parents[2]
REPOSITORY='mrycguo/narvia'


def validate(directory, tag, commit):
    if not re.fullmatch(r'v?\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?',tag):
        raise ValueError('Release tag must be a semantic version')
    if not re.fullmatch(r'[0-9a-f]{40}',commit):
        raise ValueError('Release requires a full source commit')
    contract=json.loads((ROOT/'docs/narvia/release-contract.json').read_text())
    found={}
    for name in [item['narvia'] for item in contract['assets']]:
        matches=[p for p in directory.rglob(name) if p.is_file() and not p.is_symlink()]
        if len(matches)!=1 or matches[0].stat().st_size==0:
            raise ValueError(f'Release asset must exist exactly once and be nonempty: {name}')
        found[name]=matches[0]
    metadata_paths=list(directory.rglob('narvia-distribution.json'))
    if len(metadata_paths)!=1:
        raise ValueError('Exactly one verified distribution identity manifest is required')
    metadata=json.loads(metadata_paths[0].read_text())
    if metadata.get('repository')!=REPOSITORY or metadata.get('commit')!=commit or metadata.get('tag')!=tag:
        raise ValueError('Distribution identity does not match repository, commit and tag')
    if metadata.get('displayName')!='Narvia' or metadata.get('bundleId')!='io.github.mrycguo.narvia':
        raise ValueError('Distribution must carry the independent Narvia product identity')
    declared=metadata.get('sha256',{})
    for name,path in found.items():
        with path.open('rb') as stream:
            digest=hashlib.file_digest(stream,'sha256').hexdigest()
        if declared.get(name)!=digest:
            raise ValueError(f'Distribution hash missing or mismatched: {name}')
    appcast=ET.parse(found['appcast.xml'])
    enclosures=list(appcast.getroot().iter('enclosure'))
    required_update_assets={'narvia-macos.dmg','narvia-windows-installer.exe'}
    if not required_update_assets.issubset({x.attrib.get('url','').rsplit('/',1)[-1] for x in enclosures}):
        raise ValueError('Updater feed must cover both macOS and Windows')
    for enclosure in enclosures:
        url=enclosure.attrib.get('url','')
        if not url.startswith(f'https://github.com/{REPOSITORY}/releases/download/{tag}/narvia-'):
            raise ValueError('Updater enclosure must point to this Narvia release')
    sums=directory/'SHA256SUMS'
    sums.write_text(''.join(f'{declared[name]}  {name}\n' for name in sorted(found)))
    return [str(p) for p in found.values()]+[str(metadata_paths[0]),str(sums)]


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--assets',type=Path,required=True)
    parser.add_argument('--tag',required=True)
    parser.add_argument('--commit',required=True)
    args=parser.parse_args()
    try:
        files=validate(args.assets,args.tag,args.commit)
    except (ValueError,OSError,json.JSONDecodeError,ET.ParseError) as error:
        parser.exit(1,f'Release validation failed: {error}\n')
    print(json.dumps(files))


if __name__=='__main__':
    main()
