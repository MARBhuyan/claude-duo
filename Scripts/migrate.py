#!/usr/bin/env python3
"""Copy a legacy switcher installation into Claude Duo; never overwrite existing state."""
import argparse, fcntl, json, os, shutil, tempfile
from pathlib import Path

def migrate(old: Path, new: Path) -> bool:
    if (new / 'state.json').exists() or not (old / 'state.json').exists():
        return False
    # Running account helpers hold these locks; migration waits until they are closed.
    for file in (old / 'desktops').glob('*/desktop.lock'):
        with file.open('r+') as lock:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError('Close separate Claude desktops before upgrading.')
    new.parent.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix='ClaudeDuo-migration-', dir=new.parent))
    try:
        os.chmod(stage, 0o700)
        for item in old.iterdir():
            if item.name in {'signing', 'app-backups', 'update-backups'}:
                continue
            dest = stage / item.name
            if item.is_dir():
                shutil.copytree(item, dest, symlinks=True)
            else:
                shutil.copy2(item, dest, follow_symlinks=False)
        state = json.loads((stage / 'state.json').read_text())
        for profile in state.get('profiles', []):
            desktop = profile.get('desktop')
            if isinstance(desktop, dict) and not desktop.get('chromeProfile'):
                desktop['chromeProfile'] = 'ClaudeSwitcher-' + profile['id']
        (stage / 'state.json').write_text(json.dumps(state, indent=2) + '\n')
        os.chmod(stage / 'state.json', 0o600)
        if new.exists():
            if any(p.is_file() or p.is_symlink() for p in new.rglob('*')):
                raise RuntimeError('Claude Duo already contains data. It was kept unchanged.')
            shutil.rmtree(new)  # Only empty directories, such as those made by a demo render.
        stage.rename(new)
        return True
    finally:
        if stage.exists():
            shutil.rmtree(stage)

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('old', type=Path)
    parser.add_argument('new', type=Path)
    args = parser.parse_args()
    print('Migrated existing switcher data; originals retained.' if migrate(args.old, args.new) else 'Existing data retained; no migration needed.')
