# Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
"""Maya help probe - canonical command/method existence checker.

Usage via maya_batch:
    maya_batch -proj "D:\project" -command "python \"import sys; sys.path.insert(0, r'D:\ai\buildMe\ps1\teamworkai_bin'); import maya_help_probe; print(maya_help_probe.check_command('createExpression'))\""

Usage via mayapy.exe:
    mayapy.exe -c "import maya.standalone; maya.standalone.initialize(); import sys; sys.path.insert(0, r'D:\ai\buildMe\ps1\teamworkai_bin'); import maya_help_probe; import json; print(json.dumps(maya_help_probe.check_command('createExpression'), indent=2))"

Returns a dict with fields:
    name, cmds_help, whatIs, exists, hasattr_cmds, verdict
verdict is one of: "exists_command", "exists_procedure", "exists_script", "absent", "error"

Kinds (CLI): command, om2, om1 - требуют Maya; help - официальные ссылки Autodesk без Maya;
where - кросс-резолвер символа по командам, OM1 и OM2 (с опорой на maya-api-diff);
pydoc - хелп любой библиотеки из импортов (stdlib, numpy, maya.*) через pydoc/inspect.
"""
from __future__ import annotations
import json


def check_command(name):
    """Check if a MEL command or Python wrapper exists. Returns a dict."""
    result = {
        'name': name,
        'cmds_help': None,
        'whatIs': None,
        'exists': None,
        'hasattr_cmds': None,
        'verdict': 'error',
    }
    try:
        import maya.cmds as cmds
        result['cmds_help'] = cmds.help(name)
        if 'no command named' in (result['cmds_help'] or '').lower():
            result['verdict'] = 'absent'
    except Exception as e:
        result['cmds_help'] = 'ERROR: ' + str(e)

    try:
        import maya.mel as mel
        result['whatIs'] = mel.eval('whatIs "' + name + '"')
        if isinstance(result['whatIs'], str):
            wt = result['whatIs'].lower()
            if 'command' in wt and 'unknown' not in wt:
                result['verdict'] = 'exists_command'
            elif 'procedure' in wt:
                result['verdict'] = 'exists_procedure'
            elif 'script' in wt and 'unknown' not in wt:
                result['verdict'] = 'exists_script'
            elif 'unknown' in wt:
                if result['verdict'] != 'absent':
                    result['verdict'] = 'absent'
    except Exception as e:
        result['whatIs'] = 'ERROR: ' + str(e)

    try:
        import maya.mel as mel
        result['exists'] = int(mel.eval('exists "' + name + '"'))
        if result['exists'] == 1 and result['verdict'] == 'absent':
            result['verdict'] = 'exists_procedure'
        elif result['exists'] == 0 and result['verdict'] not in ('absent',):
            result['verdict'] = 'absent'
    except Exception as e:
        result['exists'] = 'ERROR: ' + str(e)

    try:
        import maya.cmds as cmds
        result['hasattr_cmds'] = bool(hasattr(cmds, name))
    except Exception as e:
        result['hasattr_cmds'] = 'ERROR: ' + str(e)

    return result


def check_om2_method(class_name, method_name):
    """Check if an OpenMaya 2.0 class has a method. Returns a dict."""
    result = {
        'class': class_name,
        'method': method_name,
        'class_exists': False,
        'method_exists': False,
        'doc': None,
        'all_methods': [],
    }
    try:
        import maya.api.OpenMaya as om2
        cls = getattr(om2, class_name, None)
        if cls is None:
            return result
        result['class_exists'] = True
        result['method_exists'] = hasattr(cls, method_name)
        result['all_methods'] = [m for m in dir(cls) if not m.startswith('_')]
        if result['method_exists']:
            attr = getattr(cls, method_name)
            result['doc'] = getattr(attr, '__doc__', None)
    except Exception as e:
        result['doc'] = 'ERROR: ' + str(e)
    return result


def check_om1_method(class_name, method_name):
    """Check if an OpenMaya 1.0 class has a method. Returns a dict."""
    result = {
        'class': class_name,
        'method': method_name,
        'class_exists': False,
        'method_exists': False,
        'doc': None,
        'all_methods': [],
    }
    try:
        import maya.OpenMaya as om
        cls = getattr(om, class_name, None)
        if cls is None:
            return result
        result['class_exists'] = True
        result['method_exists'] = hasattr(cls, method_name)
        result['all_methods'] = [m for m in dir(cls) if not m.startswith('_')]
        if result['method_exists']:
            attr = getattr(cls, method_name)
            result['doc'] = getattr(attr, '__doc__', None)
    except Exception as e:
        result['doc'] = 'ERROR: ' + str(e)
    return result


def build_help_recipe(name):
    """Официальные ссылки Autodesk для команды (kind=help). Maya не нужна."""
    return {
        'command': name,
        'python_doc': 'https://help.autodesk.com/cloudhelp/2026/ENU/Maya-Tech-Docs/CommandsPython/' + name + '.html',
        'python_index': 'https://help.autodesk.com/cloudhelp/2026/ENU/Maya-Tech-Docs/CommandsPython/index_all.html',
        'mel_doc': 'https://help.autodesk.com/cloudhelp/2026/ENG/Maya-Tech-Docs/ENG/maya_cmds/' + name + '.html',
        'current_doc': 'https://help.autodesk.com/cloudhelp/ENU/MayaCRE-Tech-Docs/CommandsPython/' + name + '.html',
        'open_in_maya': 'cmds.help("' + name + '", documentation=True, language="python")',
        'note': 'help.autodesk.com отвечает 403 ботам - открывай ссылки в браузере.',
    }


def resolve_where(symbol):
    """Кросс-резолвер: где живёт символ - команда, OM1, OM2 (kind=where)."""
    result = {
        'symbol': symbol,
        'target': None,
        'command': None,
        'docs': None,
        'om1': None,
        'om2': None,
        'found_in': [],
        'verdict': 'error',
        'notes': [],
    }
    if '.' in symbol:
        class_name, method_name = symbol.split('.', 1)
        result['target'] = 'class_method'
        result['om1'] = check_om1_method(class_name, method_name)
        result['om2'] = check_om2_method(class_name, method_name)
        in_om1 = bool(result['om1']['class_exists'] and result['om1']['method_exists'])
        in_om2 = bool(result['om2']['class_exists'] and result['om2']['method_exists'])
        if in_om1:
            result['found_in'].append('om1')
        if in_om2:
            result['found_in'].append('om2')
        if in_om1 and in_om2:
            result['verdict'] = 'exists_both'
        elif in_om1:
            result['verdict'] = 'exists_om1_only'
        elif in_om2:
            result['verdict'] = 'exists_om2_only'
        elif result['om1']['class_exists'] or result['om2']['class_exists']:
            result['verdict'] = 'method_absent'
        else:
            result['verdict'] = 'absent'
        if result['verdict'] == 'exists_om1_only':
            result['notes'].append(
                'Метод есть только в OM1 - типичный разрыв API 1.0/2.0, '
                'см. maya-api-diff: https://github.com/matiascodesal/maya-api-diff')
        elif result['verdict'] == 'exists_om2_only':
            result['notes'].append('Метод есть только в OM2 (API 2.0), в OM1 его нет.')
    elif symbol[:1].isupper():
        result['target'] = 'class'
        result['om1'] = check_om1_method(symbol, '')
        result['om2'] = check_om2_method(symbol, '')
        in_om1 = bool(result['om1']['class_exists'])
        in_om2 = bool(result['om2']['class_exists'])
        if in_om1:
            result['found_in'].append('om1')
        if in_om2:
            result['found_in'].append('om2')
        if in_om1 and in_om2:
            result['verdict'] = 'exists_both'
        elif in_om1:
            result['verdict'] = 'exists_om1_only'
            result['notes'].append(
                'Класс есть только в OM1 - типичный разрыв API 1.0/2.0, '
                'см. maya-api-diff: https://github.com/matiascodesal/maya-api-diff')
        elif in_om2:
            result['verdict'] = 'exists_om2_only'
        else:
            result['verdict'] = 'absent'
    else:
        result['target'] = 'command'
        result['command'] = check_command(symbol)
        result['docs'] = build_help_recipe(symbol)
        verdict = result['command']['verdict']
        result['verdict'] = verdict
        if verdict == 'exists_command':
            result['found_in'].append('command')
        elif verdict == 'exists_procedure':
            result['found_in'].append('mel_procedure')
        elif verdict == 'exists_script':
            result['found_in'].append('script')
        if result['command']['hasattr_cmds'] is True:
            result['found_in'].append('python_wrapper')
        if verdict == 'exists_command' and result['command']['hasattr_cmds'] is False:
            result['notes'].append('Python-обёртки нет - команда доступна через mel.eval.')
        elif verdict == 'absent':
            result['notes'].append(
                'Команды нет в этой сборке - сверь имя по индексу: '
                + result['docs']['python_index'])
    return result


def resolve_pydoc(module_name, symbol=None):
    """Хелп по библиотеке (kind=pydoc): stdlib, numpy, maya.* через pydoc.

    module_name - полное имя модуля (shutil, numpy.linalg, maya.mel);
    symbol - необязательный атрибут модуля (copy, svd, eval).
    Вердикты: doc_found, structure_only, symbol_absent, module_absent, error.
    """
    import importlib

    result = {
        'module': module_name,
        'symbol': symbol,
        'verdict': 'error',
        'module_version': None,
        'module_doc': None,
        'symbol_doc': None,
        'pydoc_lines': None,
        'pydoc_head': None,
        'dir_sample': [],
        'docs_url': None,
        'notes': [],
    }

    try:
        mod = importlib.import_module(module_name)
    except Exception as e:
        result['verdict'] = 'module_absent'
        result['notes'].append('IMPORT_ERROR: ' + str(e))
        return result

    # Версия верхнеуровневого пакета (numpy.linalg -> numpy.__version__).
    top_name = module_name.split('.')[0]
    try:
        top = importlib.import_module(top_name)
        ver = getattr(top, '__version__', None)
        if ver is not None:
            result['module_version'] = str(ver)
    except Exception:
        pass

    mdoc = getattr(mod, '__doc__', None)
    if mdoc:
        result['module_doc'] = '\n'.join(mdoc.splitlines()[:15])

    # Рецепт официальных онлайн-доков.
    if top_name == 'maya':
        result['docs_url'] = 'https://help.autodesk.com/cloudhelp/2026/ENU/Maya-Tech-Docs/'
        result['notes'].append('help.autodesk.com отвечает 403 ботам - открывай в браузере.')
    elif top_name == 'numpy':
        result['docs_url'] = 'https://numpy.org/doc/stable/'
    else:
        result['docs_url'] = 'https://docs.python.org/3/library/' + top_name + '.html'

    target = mod
    if symbol:
        missing = object()
        attr = getattr(mod, symbol, missing)
        if attr is missing:
            # numpy-эвристика: np.svd -> numpy.linalg.svd и т.п.
            hint = None
            if top_name == 'numpy':
                for sub_name in ('linalg', 'random', 'fft', 'ma'):
                    sub = getattr(mod, sub_name, None)
                    if sub is not None and hasattr(sub, symbol):
                        hint = 'numpy.' + sub_name + '.' + symbol
                        attr = getattr(sub, symbol)
                        break
            if attr is missing:
                result['verdict'] = 'symbol_absent'
                result['notes'].append('SYMBOL_NOT_FOUND: ' + module_name + '.' + symbol)
                return result
            result['notes'].append('SYMBOL_NOT_IN_ROOT: ' + symbol + ' -> ' + hint)
        target = attr
        sdoc = getattr(attr, '__doc__', None)
        if sdoc:
            result['symbol_doc'] = '\n'.join(sdoc.splitlines()[:30])
            result['verdict'] = 'doc_found'
        else:
            result['verdict'] = 'structure_only'
            result['notes'].append('SYMBOL_DOC_EMPTY - используй dir_sample и онлайн-доки.')
    else:
        result['verdict'] = 'doc_found' if mdoc else 'structure_only'
        if not mdoc:
            result['notes'].append('MODULE_DOC_EMPTY - используй dir_sample и онлайн-доки.')

    # pydoc-рендер даёт структуру даже при пустом __doc__ (OM1, OpenMayaUI).
    try:
        import pydoc
        txt = pydoc.render_doc(target, renderer=pydoc.plaintext)
        lines = txt.splitlines()
        result['pydoc_lines'] = len(lines)
        result['pydoc_head'] = '\n'.join(lines[:25])
    except Exception as e:
        result['pydoc_head'] = 'PYDOC_ERROR: ' + str(e)

    names = [n for n in dir(target) if not n.startswith('_')]
    if not names and target is not mod:
        # У функции/класса может не быть публичных членов - покажем модуль.
        names = [n for n in dir(mod) if not n.startswith('_')]
    result['dir_sample'] = names[:40]
    return result


if __name__ == '__main__':
    import sys
    if len(sys.argv) < 3:
        print(json.dumps({
            'usage': 'maya_help_probe.py <kind> <name> [method]',
            'kinds': ['command', 'om2', 'om1', 'help', 'where', 'pydoc'],
            'examples': [
                'maya_help_probe.py command createExpression',
                'maya_help_probe.py om2 MGlobal executeCommand',
                'maya_help_probe.py om1 MGlobal executeCommand',
                'maya_help_probe.py help expression',
                'maya_help_probe.py where MGlobal.getActiveSelectionList',
                'maya_help_probe.py pydoc numpy.linalg svd',
                'maya_help_probe.py pydoc shutil copy',
            ],
        }, indent=2))
        sys.exit(0)
    kind = sys.argv[1]
    name = sys.argv[2]
    # CLI-режим: для Maya-зависимых kind инициализируем standalone-сессию.
    # Без неё maya.cmds/maya.mel импортируются, но команды не зарегистрированы.
    # pydoc для maya.* тоже требует standalone-init; stdlib/numpy - нет.
    if kind in ('command', 'om2', 'om1', 'where') or (
            kind == 'pydoc' and name.split('.')[0] == 'maya'):
        try:
            import maya.standalone
            maya.standalone.initialize()
        except Exception:
            pass
    if kind == 'command':
        print(json.dumps(check_command(name), indent=2, default=str))
    elif kind == 'om2':
        method = sys.argv[3] if len(sys.argv) > 3 else ''
        print(json.dumps(check_om2_method(name, method), indent=2, default=str))
    elif kind == 'om1':
        method = sys.argv[3] if len(sys.argv) > 3 else ''
        print(json.dumps(check_om1_method(name, method), indent=2, default=str))
    elif kind == 'help':
        print(json.dumps(build_help_recipe(name), indent=2, default=str))
    elif kind == 'where':
        print(json.dumps(resolve_where(name), indent=2, default=str))
    elif kind == 'pydoc':
        symbol = sys.argv[3] if len(sys.argv) > 3 else None
        print(json.dumps(resolve_pydoc(name, symbol), indent=2, default=str))
    else:
        print(json.dumps({'error': 'unknown kind: ' + kind}, indent=2))
        sys.exit(1)