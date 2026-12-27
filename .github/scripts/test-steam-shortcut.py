"""Run the helper's JavaScript against a fake Steam library, offline."""
import importlib
import json
import subprocess
import sys
import tempfile
from functools import partial
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, 'frame')
shortcut = importlib.import_module('steam-shortcut')
name = 'Chromium "XR"'
updates = []
removals = []
created = {}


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


def evaluate_empty_library(js, add_result=5):
    script = '''
        const appStore = {allApps: []};
        const shortcuts = {};
        const SteamClient = {Apps: {
            async AddShortcut(name, exe) {
                const id = ''' + json.dumps(add_result) + ''';
                if (id === 5) shortcuts[id] = {name, exe};
                return id;
            },
            SetShortcutName(id, name) { shortcuts[id].name = name; },
            SetShortcutStartDir(id, dir) { shortcuts[id].dir = dir; },
            SetShortcutIcon(id, icon) { shortcuts[id].icon = icon; }
        }};
        Promise.resolve((''' + js + ''')).then(value =>
            console.log(JSON.stringify({value, shortcuts})));
    '''
    result = json.loads(subprocess.check_output(['node', '-e', script]))
    created.update(result['shortcuts'])
    return result['value']


with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / 'steam-appid'
    shortcut.ensure(evaluate, name, '/test/launcher', '/test', '', path)
    assert updates == [3] and shortcut.read_id(path) == 3
    path.write_text('4\n')
    shortcut.ensure(evaluate, name, '/test/launcher', '/test', '', path)
    assert updates == [3, 4] and shortcut.read_id(path) == 4
    shortcut.remove(evaluate, name, path)
    assert removals == [3, 4] and not path.exists()

    failed_lookup = Mock(return_value=None)
    try:
        shortcut.ensure(failed_lookup, name, '/test/launcher', '/test', '', path)
    except SystemExit:
        pass
    else:
        raise AssertionError('Expected a failed lookup to stop installation')
    assert failed_lookup.call_count == 1 and not path.exists()

    # Run the command through CDP, including an event between replies.
    def frame(payload):
        data = json.dumps(payload).encode()
        return bytes([0x81, len(data)]) + data

    with patch.object(shortcut, 'target_ws', return_value='ws://127.0.0.1:8080/test') as discover, \
            patch('socket.create_connection') as connect, \
            patch.object(sys, 'argv', ['steam-shortcut.py', 'ensure', name, '/exe', '/', '', str(path)]):
        connect.return_value.recv.side_effect = [
            b'HTTP/1.1 101 Switching Protocols\r\n\r\n',
            frame({'id': 1, 'result': {'result': {'value': []}}}),
            frame({'method': 'Runtime.consoleAPICalled'}),
            frame({'id': 2, 'result': {'result': {'value': 5}}}),
        ]
        shortcut.main()
        assert shortcut.read_id(path) == 5
        discover.assert_called_once()
        connect.assert_called_once()

    new_path = Path(tmp) / 'new-appid'
    shortcut.ensure(evaluate_empty_library, name, '/test/launcher', '/test dir', '/icon.png', new_path)
    assert created == {'5': {
        'name': name, 'exe': '/test/launcher', 'dir': '/test dir', 'icon': '/icon.png',
    }}
    assert shortcut.read_id(new_path) == 5

    invalid_id = partial(evaluate_empty_library, add_result=True)
    try:
        shortcut.ensure(invalid_id, name, '/test/launcher', '/test', '/icon.png', new_path)
    except SystemExit:
        pass
    else:
        raise AssertionError('Expected a boolean shortcut ID to stop installation')
    assert shortcut.read_id(new_path) == 5
