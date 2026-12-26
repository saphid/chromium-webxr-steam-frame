"""Run the helper's JavaScript against a fake Steam library, offline."""
import importlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import Mock

sys.path.insert(0, 'frame')
shortcut = importlib.import_module('steam-shortcut')
name = 'Chromium "XR"'
updates = []
removals = []


def evaluate(js):
    script = '''
        const appStore = {allApps: [
            {app_type: 1, appid: 1, display_name: 'Chromium "XR"'},
            {app_type: 1073741824, appid: 2, display_name: 'Other'},
            {app_type: 1073741824, appid: 3, display_name: 'Chromium "XR"'},
            {app_type: 1073741824, appid: 4, display_name: 'Renamed'}
        ]};
        const updates = [], removals = [];
        const SteamClient = {Apps: {
            SetShortcutExe(id) { updates.push(id); },
            SetShortcutStartDir() {},
            RemoveShortcut(id) { removals.push(id); }
        }};
        const value = (''' + js + ''');
        console.log(JSON.stringify({value, updates, removals}));
    '''
    result = json.loads(subprocess.check_output(['node', '-e', script]))
    if 'value' in result:
        assert result['value'] in ([3], [3, 4]), 'lookup returned unrelated shortcuts'
    updates.extend(result['updates'])
    removals.extend(result['removals'])
    return result.get('value')


shortcut.evaluate = evaluate
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / 'steam-appid'
    shortcut.ensure(name, '/test/launcher', '/test', '', path)
    assert updates == [3] and shortcut.read_id(path) == 3
    path.write_text('4\n')
    shortcut.ensure(name, '/test/launcher', '/test', '', path)
    assert updates == [3, 4] and shortcut.read_id(path) == 4
    shortcut.remove(name, path)
    assert removals == [3, 4] and not path.exists()

    shortcut.evaluate = Mock(return_value=None)
    try:
        shortcut.ensure(name, '/test/launcher', '/test', '', path)
    except SystemExit:
        pass
    else:
        raise AssertionError('Expected a failed lookup to stop installation')
    assert shortcut.evaluate.call_count == 1 and not path.exists()
