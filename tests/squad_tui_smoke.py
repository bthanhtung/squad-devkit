#!/usr/bin/env python3
import fcntl
import importlib.util
import json
import re
import os
import pty
import select
import signal
import sqlite3
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/squad-tui.py'


def wait_for(check, process, timeout=5):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if check():
            return
        if process.poll() is not None:
            raise AssertionError(f'TUI exited early: {process.returncode}')
        time.sleep(0.05)
    raise AssertionError('timed out waiting for TUI')


def main():
    # Deterministic glyphs and snapshot width, whatever the caller's terminal.
    os.environ['SQUAD_ASCII'] = '0'
    os.environ.pop('COLUMNS', None)
    os.environ.pop('NO_COLOR', None)
    with tempfile.TemporaryDirectory() as directory:
        db = Path(directory) / '.squad' / 'messages #?.db'
        db.parent.mkdir()
        config = Path(directory) / 'claude'
        os.environ['CLAUDE_CONFIG_DIR'] = str(config)
        slug = re.sub(r'[^A-Za-z0-9]', '-', str(Path(directory).resolve()))
        transcript = config / 'projects' / slug / 'x.jsonl'
        transcript.parent.mkdir(parents=True)
        transcript.write_text('malformed\n' + json.dumps({'message': {'usage': {'input_tokens': 40000, 'cache_read_input_tokens': 7000, 'cache_creation_input_tokens': 1000}}}) + '\n')
        report = Path(directory) / 'report'
        report.write_text('squad-worker: metadata\n[dev-tui · codex] report: path\nWorktree: path\nPlan: ignored\nVerify: ignored\nBase: hash\nDiff: path\nChanged: files\nScope: ok\nReview: ok\nMerge: no\nDiscard: no\n- **Implemented feature**\n')
        status = Path(directory) / 'worker.status'
        status.write_text(f'role=developer\nmodel_tier=balanced\nreport={report}\nverify=check\nverify_exit=0\nfinished=4\n')
        ready = Path(directory) / 'ready'
        missing = subprocess.check_output([sys.executable, str(SCRIPT), '--db', str(db), '--snapshot'], text=True)
        assert str(db) in missing
        with sqlite3.connect(db) as conn:
            conn.executescript('''
                CREATE TABLE agents(id, role, status, client_type, last_seen, archived_at, joined_at);
                CREATE TABLE worker_runs(workspace, run_name, worker_id, engine, state, verdict, tokens_in, tokens_cached, tokens_out, worktree, status_mtime, status_file, details);
                CREATE TABLE tasks(id, title, status, assigned_to, updated_at);
                CREATE TABLE messages(id, from_agent, to_agent, content, created_at);
                INSERT INTO agents VALUES ('manager-2', 'manager', 'active', 'codex', 0, NULL, 1);
                INSERT INTO agents VALUES ('joined', 'developer', 'active', 'codex', 0, NULL, 2);
                INSERT INTO agents VALUES ('worker-one', 'developer', 'active', 'codex', 0, NULL, 3);
                INSERT INTO worker_runs VALUES ('ws', 'worker-one', 'worker-one', 'codex', 'running', NULL, 12, 4, 5, '/tmp/tree', 1, '', '{"role":"developer","model":"gpt","model_tier":"fast","started":"2"}');
                INSERT INTO worker_runs VALUES ('ws', 'worker-two', 'worker-two', 'claude', 'failed', 'fail', 8, 2, 3, '/tmp/tree-two', 2, '', '{"started":"1","finished":"3","verify":"check","verify_exit":"1"}');
                INSERT INTO worker_runs VALUES ('ws', 'worker-three', 'worker-three', 'codex', 'done', 'pass', 1, 1, 1, '/tmp/tree-three', 3, '', '{}');
                INSERT INTO tasks VALUES ('task-1', 'Build feature', 'in_progress', 'worker-one', 1);
                INSERT INTO messages VALUES (1, 'manager-2', 'worker-one', 'hello worker', 1);
            ''')
        with sqlite3.connect(db) as conn:
            conn.execute("UPDATE worker_runs SET status_file=? WHERE worker_id='worker-three'", (str(status),))
            conn.commit()
            assert conn.execute('PRAGMA journal_mode=WAL').fetchone()[0] == 'wal'
        assert not Path(str(db) + '-wal').exists()
        snapshot = subprocess.check_output([sys.executable, str(SCRIPT), '--db', str(db), '--snapshot'], text=True)
        for value in ('manager-2', 'Build feature', 'worker-one', 'hello worker', '48k', 'kept out of manager: 30', '■ fast', 'verify ✗', 'verify ✓', 'Implemented feature'):
            assert value in snapshot, value
        spec = importlib.util.spec_from_file_location('squad_tui', SCRIPT)
        tui = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(tui)
        state = tui.fetch_state(str(db))
        conn = tui.connect_db(str(db))
        try:
            assert conn.execute('PRAGMA query_only').fetchone()[0] == 1
            try:
                conn.execute("DELETE FROM tasks")
                assert False, 'query_only must reject writes'
            except sqlite3.OperationalError:
                pass
        finally:
            conn.close()
        def lines(canvas):
            return ["".join(text for text, _ in row) for row in canvas]
        assert 'nothing to review' in '\n'.join(lines(tui.dashboard_canvas(state, str(db), 120, 0)))
        pending = dict(state['runs'][0], worker_id='review-worker', state='COMPLETED', worktree=directory,
                       verify_exit='0', scope_violation='0', merged=None, discarded=None)
        def review_text(runs):
            return '\n'.join(lines(tui.dashboard_canvas(dict(state, runs=runs, review_runs=[]), str(db), 160, 0)))
        assert 'review-worker · COMPLETED · verify ✓ · scope ok' in review_text([pending])
        separate = dict(state, review_runs=[pending])
        assert 'review-worker · COMPLETED · verify ✓ · scope ok' in '\n'.join(lines(tui.dashboard_canvas(separate, str(db), 160, 0)))
        with sqlite3.connect(db) as conn:
            conn.execute("INSERT INTO worker_runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                         ('ws', 'old-review', 'old-review', 'codex', 'completed', 'pass', 0, 0, 0, directory, -1, str(status), '{}'))
            for i in range(12):
                conn.execute("INSERT INTO worker_runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                             ('ws', f'new-{i}', f'new-{i}', 'codex', 'running', None, 0, 0, 0, '', 10 + i, '', '{}'))
        loaded = tui.fetch_state(str(db))
        assert all(r['worker_id'] != 'old-review' for r in loaded['runs'])
        assert next(r for r in loaded['review_runs'] if r['worker_id'] == 'old-review')['verify_exit'] == '0'
        assert 'old-review · completed · verify ✓ · scope ok' in '\n'.join(lines(tui.dashboard_canvas(loaded, str(db), 160, 0)))
        assert 'nothing to review' in review_text([dict(pending, merged='yes')])
        assert 'nothing to review' in review_text([dict(pending, discarded='yes')])
        assert 'nothing to review' in review_text([dict(pending, worktree=str(Path(directory) / 'missing'))])
        assert 'nothing to review' in review_text([dict(pending, state='running'), pending])
        assert 'verify ✗ · scope violation' in review_text([dict(pending, verify_exit='1', scope_violation='1')])
        assert 'verify — · scope ok' in review_text([dict(pending, verify_exit=None)])
        reviews = review_text([dict(pending, worker_id=f'review-{i}') for i in range(6)])
        assert all(f'review-{i} · COMPLETED' in reviews for i in range(4))
        assert 'review-4 · COMPLETED' not in reviews and '+2 more' in reviews
        status.write_text('merged=yes\ndiscarded=yes\nscope_violation=1\n')
        detail = {'status_file': str(status)}
        tui.run_details(detail)
        assert (detail['merged'], detail['discarded'], detail['scope_violation']) == ('yes', 'yes', '1')
        wide_canvas = tui.dashboard_canvas(state, str(db), 120, 0)
        wide = lines(wide_canvas)
        assert wide[1] == 'workers (all runs): 21 in · 7 cached · 9 out'
        assert wide[2] == 'manager context: 48k · kept out of manager: 30'
        assert [color for _, color in wide_canvas[3]] == [3, 2, 1, 1]
        assert next(color for row in wide_canvas for text, color in row if 'developer · gpt ' in text) == wide_canvas[3][0][1]
        assert next(color for row in wide_canvas for text, color in row if text.startswith('manager-2 · manager')) == wide_canvas[3][3][1]
        assert 'developer · codex [active]' in '\n'.join(wide) and 'joined agent' in '\n'.join(wide)
        assert sum('┌ worker-one' in row for row in wide) == 1
        assert tui.result_line({'report': str(report)}) == 'Implemented feature'
        next_frame = lines(tui.dashboard_canvas(state, str(db), 120, 1))
        narrow = lines(tui.dashboard_canvas(state, str(db), 45, 0))
        assert narrow[1] == tui.trunc(wide[1], 45) and narrow[2] == tui.trunc(wide[2], 45)
        def position(canvas, text):
            return next((y, row.index(text)) for y, row in enumerate(canvas) if text in row)
        assert position(wide, 'MANAGER / ADVISOR')[1] < position(wide, '┌ MANAGER ─')[1]
        assert position(wide, '┌ MANAGER ─')[0] < position(wide, 'TASK & WORKTREE LAYER')[0] < position(wide, 'worker-one')[0]
        assert position(wide, 'worker-one')[0] < position(wide, 'MANAGER REVIEW')[0] < position(wide, 'SESSION LOG')[0]
        assert any('┬' in row for row in wide) and any('┴' in row for row in wide)
        assert position(wide, '┌ worker-one')[0] == position(wide, '┌ worker-two')[0] == position(wide, '┌ worker-three')[0]
        assert state['tokens_cached'] == 7 and state['manager_context'] == 48000
        broken = {'details': '{broken', 'status_file': str(Path(directory) / 'missing')}
        tui.run_details(broken)
        assert broken['role'] is None and tui.result_line(broken) == '—'
        assert tui.read_manager_context(Path(directory) / 'missing') is None
        assert next(r for r in state['runs'] if r['worker_id'] == 'worker-three')['role'] == 'developer'
        assert 'developer · gpt [RUN]' in '\n'.join(wide)
        assert any('█' in row for row in wide)
        zero_tokens = dict(state, runs=[dict(state['runs'][1], tokens_in=0, tokens_out=0, state='failed', verdict=None, report=None)])
        zero_card = '\n'.join(lines(tui.dashboard_canvas(zero_tokens, str(db), 120, 0)))
        assert 'no model usage' in zero_card and '0 tok' not in zero_card
        running_card = '\n'.join(lines(tui.dashboard_canvas(dict(state, runs=[dict(state['runs'][0], tokens_in=0, tokens_out=0, state='running', verdict=None, report=None)]), str(db), 160, 0)))
        assert 'tokens at turn end' in running_card
        token_card = '\n'.join(lines(tui.dashboard_canvas(dict(state, runs=[dict(state['runs'][0], tokens_in=45000, tokens_out=0)]), str(db), 160, 0)))
        assert '45k tok' in token_card
        assert [event[0] for event in tui.events(state)] == sorted(event[0] for event in tui.events(state))
        assert all(row.index('│', 1) == 119 for row in wide if 'verify ✓' in row or 'verify ✗' in row)
        assert wide != next_frame and sum(row.count('●') for row in wide) > 0
        actual = lines(tui.dashboard_canvas(state, str(db), 97, 0))
        assert position(actual, 'TASK & WORKTREE LAYER')[0] < position(actual, 'SESSION LOG')[0] < 45
        assert position(actual, 'hello worker')[0] < 45
        single = dict(state, runs=[next(r for r in state['runs'] if r['state'] == 'running')])
        single_frames = [lines(tui.dashboard_canvas(single, str(db), 97, frame)) for frame in range(2)]
        assert single_frames[0] != single_frames[1]
        assert all(sum(row.count('●') for row in frame) == 1 for frame in single_frames)
        assert position(actual, '┌ worker-one')[0] == position(actual, '┌ worker-three')[0]
        assert position(actual, '┌ worker-two')[0] < position(actual, 'MANAGER REVIEW')[0]
        runs = [dict(state['runs'][0], worker_id=f'graph-{i}', state='running') for i in range(11)]
        graph = lines(tui.dashboard_canvas(dict(state, runs=runs[:7] + [dict(runs[0], state='done')]), str(db), 120, 0))
        assert sum('┌ graph-0' in row for row in graph) == 1
        assert position(graph, '┌ graph-0')[0] == position(graph, '┌ graph-2')[0]
        assert position(graph, '┌ graph-3')[0] > position(graph, '┌ graph-0')[0]
        assert position(graph, '┌ graph-6')[0] < position(graph, 'MANAGER REVIEW')[0]
        overflow = lines(tui.dashboard_canvas(dict(state, runs=runs), str(db), 120, 0))
        assert '+2 more workers' in '\n'.join(overflow)
        assert '┌ graph-9' not in '\n'.join(overflow)
        now = int(time.time())
        leaders = [dict(state['agents'][0], id='idle-leader', role='manager', last_seen=now - 3900),
                   dict(state['agents'][0], id='active-leader', role='advisor', last_seen=now - 60)]
        leader_canvas = lines(tui.dashboard_canvas(dict(state, agents=leaders), str(db), 140, 0))
        assert 'idle 1h05m' in '\n'.join(leader_canvas)
        assert sum('idle ' in row for row in leader_canvas) == 1
        idle_row = next(row for row in leader_canvas if 'idle ' in row)
        assert '…' not in idle_row
        extra = dict(state, runs=state['runs'] + [dict(state['runs'][0], worker_id='worker-four')])
        larger = lines(tui.dashboard_canvas(extra, str(db), 160, 0))
        assert position(larger, '┌ worker-four')[0] == position(larger, '┌ worker-one')[0]
        idle = dict(state, runs=[dict(r, state='done') for r in state['runs']])
        assert lines(tui.dashboard_canvas(idle, str(db), 120, 0)) == lines(tui.dashboard_canvas(idle, str(db), 120, 1))
        grid = lines(tui.dashboard_canvas(extra, str(db), 80, 0))
        row = next(row for row in grid if '┌ worker-four' in row)
        assert len(row) == 80 and row.index('┐') == 25 and row.endswith(' ' * 28)
        assert position(narrow, 'MANAGER / ADVISOR')[0] < position(narrow, 'TASKS & WORKTREES')[0]
        assert position(narrow, 'SESSION LOG')[0] < position(narrow, '┌ worker-one')[0] < position(narrow, '┌ worker-two')[0]
        busy = dict(state, tasks=[dict(state['tasks'][0], id=f'task-{i}', title=f'Task {i}') for i in range(162)])
        for width in (45, 120):
            canvas = lines(tui.dashboard_canvas(busy, str(db), width, 0))
            assert position(canvas, 'worker-one')[0] < 20
            assert position(canvas, 'SESSION LOG')[0] < position(canvas, 'Task 161')[0]
        assert tui.render_snapshot(state, 120, str(db)) == tui.render_snapshot(state, 120, str(db), layout='classic')
        dash_state = dict(state, tasks=[dict(state['tasks'][0]), dict(state['tasks'][0], id='task-2', title='Ship it', status='done', assigned_to=None)])
        for width in (80, 120):
            dash = tui.render_snapshot(dash_state, width, str(db), layout='dash')
            for value in ('SQUAD-DEVKIT · MANAGER DECIDES · WORKERS DIG', '■ manager · plans', '■ tester/reviewer · verifies',
                          '┌ dev · ', 'back to manager', 'session log', 'manager [ orchestrating ]', 'agents [ 1 live ]',
                          'tests [ 1/2 ✓ ]', 'manager-2 · main session', '[|] Build feature', '-> worker-one',
                          '[✓] Ship it', '-> (unassigned)', 'main context', 'hello worker', '» 3 workers'):
                assert value in dash, (width, value)
            assert all(len(line) <= width for line in dash.splitlines()), width
            assert all(len(''.join(text for text, _ in row)) <= width for row in tui.dash_canvas(dash_state, str(db), width, 0))
        assert tui.dash_canvas(dash_state, str(db), 120, 0) != tui.dash_canvas(dash_state, str(db), 120, 1)
        empty = {'exists': False, 'agents': [], 'runs': [], 'tasks': [], 'messages': []}
        empty_text = tui.render_snapshot(empty, 80, '/missing.db', layout='dash')
        assert 'Database not found: /missing.db' in empty_text and 'no token data yet' in empty_text
        dash_report = Path(directory) / 'ratio.md'
        dash_report.write_text('x' * 399 + '\n')
        ratio_runs = [{'worker_id': 'scout-a', 'role': 'scout', 'engine': 'claude', 'model': 'haiku', 'state': 'completed',
                       'tokens_in': 1000, 'tokens_cached': None, 'status_file': str(Path(directory) / 'ratio.status'),
                       'verify': 'check', 'verify_exit': '0', 'finished': '5'},
                      {'worker_id': 'tester-b', 'role': 'tester', 'engine': 'opencode', 'model': None, 'actual_model': 'glm-5.2',
                       'state': 'failed', 'finished': '6', 'tokens_in': 3000, 'tokens_cached': 0, 'status_file': str(Path(directory) / 'gone.status')}]
        ratio = tui.render_snapshot(dict(empty, exists=True, runs=ratio_runs), 100, str(db), layout='dash')
        assert '≈ 40x less' in ratio and '(est.)' in ratio and '100 tok' in ratio and '4k tok' in ratio
        assert '┌ scout · claude/haiku' in ratio and '┌ tester · opencode/glm-5.2' in ratio and '[✗]' in ratio and '[✓]' in ratio
        assert 'tests [ 1/1 ✓ ]' in ratio
        fail_row = next(row for row in tui.dash_canvas(dict(empty, exists=True, runs=ratio_runs), str(db), 100, 0)
                        if any('tester-b' in text and 'failed' in text for text, _ in row) and any(t.strip() == 'fail' for t, _ in row))
        assert next(color for text, color in fail_row if text.strip() == 'fail') == 6
        assert '✗ failed · tester-b' in ratio
        verify_fail = [dict(ratio_runs[0], verify_exit='1', report=str(dash_report))]
        verify_text = tui.render_snapshot(dict(empty, exists=True, runs=verify_fail), 100, str(db), layout='dash')
        assert '✗ verify failed · scout-a' in verify_text

        # Terminal compatibility: display width, ASCII fallback, narrow widths, no-terminal fallback.
        assert tui.disp_width('漢áb') == 4 and tui.disp_width('abc') == 3
        assert tui.disp_width(tui.trunc('漢字漢字漢字', 5)) <= 5 and tui.trunc('漢字漢字漢字', 5).endswith('…')
        wide_state = dict(dash_state, tasks=dash_state['tasks'] + [dict(state['tasks'][0], id='task-cjk', title='部署 機能 café é')],
                          messages=state['messages'] + [dict(state['messages'][0], id=2, content='全角テキスト' * 12)],
                          runs=state['runs'] + [dict(state['runs'][0], worker_id='工作者', role='開発', state='done')])
        try:
            for ascii_mode in (False, True):
                tui.ASCII = ascii_mode
                for layout in ('classic', 'dash'):
                    for width in (20, 45, 80, 120, 200):
                        text = tui.render_snapshot(wide_state, width, str(db), layout=layout)
                        assert 'SQUAD-DEVKIT' in text, (ascii_mode, layout, width)
                        assert all(tui.disp_width(line) <= width for line in text.splitlines()), (ascii_mode, layout, width)
                        assert all(tui.disp_width(''.join(t for t, _ in row)) <= width
                                   for row in tui.build_canvas(wide_state, str(db), width, 0, layout)), (layout, width)
                        assert not ascii_mode or text.isascii(), (layout, width)
                        assert not ascii_mode or '...' in text or width == 200, (layout, width)
        finally:
            tui.ASCII = False
        assert tui.render_snapshot(state, 19, str(db)) == 'terminal too narrow'
        assert tui.render_snapshot(state, 10, str(db), layout='dash') == 'terminal t'
        stacked = lines(tui.dash_canvas(dash_state, str(db), 45, 0))
        assert position(stacked, '┌ workers')[1] == 0 == position(stacked, '┌ manager-2 · main session')[1]
        assert position(stacked, '┌ workers')[0] < position(stacked, '┌ manager-2 · main session')[0]
        side = lines(tui.dash_canvas(dash_state, str(db), 80, 0))
        assert position(side, '┌ workers')[0] == position(side, '┌ manager-2 · main session')[0]
        saved = {key: os.environ.get(key) for key in ('NO_COLOR', 'TERM')}
        try:
            for no_color, term, allowed in (('', 'xterm-256color', True), ('1', 'xterm-256color', False), ('', 'dumb', False), ('', '', False)):
                os.environ['NO_COLOR'], os.environ['TERM'] = no_color, term
                assert tui.color_allowed() == allowed, (no_color, term)
        finally:
            for key, value in saved.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value
        plain_env = {k: v for k, v in os.environ.items() if k not in ('LC_ALL', 'LC_CTYPE', 'SQUAD_ASCII')}
        for extra in ({'LANG': 'C'}, {'SQUAD_ASCII': '1'}):
            for layout in ('classic', 'dash'):
                text = subprocess.check_output([sys.executable, str(SCRIPT), '--db', str(db), '--snapshot', '--layout', layout],
                                               text=True, env=dict(plain_env, COLUMNS='45', **extra))
                assert 'SQUAD-DEVKIT' in text and text.isascii(), (extra, layout)
                assert all(len(line) <= 45 for line in text.splitlines()), (extra, layout)
        for term in ('dumb', None, 'xterm-256color'):
            env = dict(plain_env, COLUMNS='60', SQUAD_ASCII='1', TERM=term or '')
            if term is None:
                env.pop('TERM')
            live = subprocess.Popen([sys.executable, str(SCRIPT), '--db', str(db), '--interval', '0.3'],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
            time.sleep(1.5)
            live.send_signal(signal.SIGINT)
            out = live.communicate(timeout=5)[0].decode('utf-8', 'replace')
            assert live.returncode == 0, (term, live.returncode, out)
            assert 'SQUAD-DEVKIT' in out and 'Traceback' not in out and '\x1b' not in out, (term, out)
            assert out.count('SQUAD-DEVKIT') >= 2 and '\n\n' in out, term
            assert all(len(line) <= 60 for line in out.splitlines()), term

        manager = subprocess.Popen(['sleep', '30'])
        master, slave = pty.openpty()
        process = None
        output = bytearray()
        def drain():
            while select.select([master], [], [], 0)[0]:
                try:
                    output.extend(os.read(master, 65536))
                except OSError:
                    break
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 100, 0, 0))
            env = dict(os.environ, TERM='xterm-256color', SQUAD_WORKER_MONITOR_READY=str(ready), SQUAD_DEVKIT_MANAGER_WRAPPER_PID=str(manager.pid))
            process = subprocess.Popen([sys.executable, str(SCRIPT), '--db', str(db), '--interval', '0.1'], stdin=slave, stdout=slave, stderr=slave, env=env)
            wait_for(lambda: (drain() or ready.exists()), process)
            drain()
            assert int(ready.read_text()) == process.pid
            assert b'SQUAD-DEVKIT' in output
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', 12, 45, 0, 0))
            os.kill(process.pid, signal.SIGWINCH)
            time.sleep(0.2)
            drain()
            output.clear()
            os.write(master, b'\x1bOB')
            def scrolled():
                drain()
                return b'2-' in output
            wait_for(scrolled, process)
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', 35, 120, 0, 0))
            os.kill(process.pid, signal.SIGWINCH)
            with sqlite3.connect(db) as conn:
                conn.execute("UPDATE tasks SET title='Updated feature'")
            def updated():
                drain()
                return b'Updated feature' in output
            wait_for(updated, process)
            os.write(master, b'q')
            wait_for(lambda: (drain() or process.poll() is not None), process)
            assert process.returncode == 0
            ready.unlink()
            process = subprocess.Popen([sys.executable, str(SCRIPT), '--db', str(db)], stdin=slave, stdout=slave, stderr=slave, env=env)
            wait_for(lambda: (drain() or ready.exists()), process)
            manager.terminate()
            manager.wait(timeout=5)
            wait_for(lambda: (drain() or process.poll() is not None), process)
            assert process.returncode == 0
        finally:
            if process and process.poll() is None:
                process.kill()
                process.wait()
            if manager.poll() is None:
                manager.kill()
                manager.wait()
            os.close(master)
            os.close(slave)

        # Old ncurses `rep` workaround: no two adjacent cells repeat a non-ASCII glyph and pair.
        try:
            tui.COLOR, tui.REP_FIX = True, 'twin'
            assert tui.rep_safe([('a███', 1), ('█─', 0), ('─', 0)]) == [('a█', 1), ('█', 1 + tui.TWIN), ('█', 1),
                                                                      ('█─', 0), ('─', tui.TWIN)]
            tui.COLOR, tui.REP_FIX = False, 'ascii'
            assert tui.rep_safe([('┌──┐ █', 1), ('█░', 0)]) == [('┌--┐ ##░', 0)]
        finally:
            tui.COLOR, tui.REP_FIX = False, ''
        ghostty = Path('/Applications/Ghostty.app/Contents/Resources/terminfo')
        if ghostty.is_dir():
            try:
                master, slave = pty.openpty()
            except OSError:
                master = None  # pty blocked (sandbox): skip the live check
            if master is not None:
                output.clear()
                process = None
                try:
                    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 50, 118, 0, 0))
                    env = {k: v for k, v in os.environ.items() if k not in ('LC_ALL', 'LC_CTYPE', 'SQUAD_ASCII', 'NO_COLOR',
                                                                           'SQUAD_DEVKIT_MANAGER_WRAPPER_PID', 'SQUAD_WORKER_MONITOR_READY')}
                    env.update(TERM='xterm-ghostty', TERMINFO=str(ghostty), LANG='en_US.UTF-8')
                    process = subprocess.Popen([sys.executable, str(SCRIPT), '--db', str(db), '--interval', '0.2', '--layout', 'dash'],
                                               stdin=slave, stdout=slave, stderr=slave, env=env)
                    end = time.monotonic() + 1.5
                    while time.monotonic() < end and process.poll() is None:
                        drain()
                        time.sleep(0.05)
                    os.write(master, b'q')
                    wait_for(lambda: (drain() or process.poll() is not None), process)
                    drain()
                    assert process.returncode == 0
                finally:
                    if process and process.poll() is None:
                        process.kill()
                        process.wait()
                    os.close(master)
                    os.close(slave)
                data = bytes(output)
                assert '█'.encode() in data and b'SQUAD-DEVKIT' in data, data[-400:]
                data.decode('utf-8')  # strict: a truncated multibyte glyph raises
                assert not re.search(rb'[\x80-\xff]\x1b\[\d+b', data), 'rep after a non-ASCII byte'

        # Locale detection: LC_CTYPE=UTF-8 alone (Terminal.app default) is Unicode; LC_ALL=C is ASCII.
        bare = {k: v for k, v in os.environ.items() if k not in ('LANG', 'LC_ALL', 'LC_CTYPE', 'SQUAD_ASCII')}
        def snap(**extra):
            return subprocess.check_output([sys.executable, str(SCRIPT), '--db', str(db), '--snapshot', '--layout', 'dash'],
                                           env=dict(bare, **extra)).decode('utf-8')
        unicode_text = snap(LC_CTYPE='UTF-8')
        assert '█' in unicode_text or '─' in unicode_text
        assert snap(LC_ALL='C').isascii() and snap().isascii() and snap(LC_ALL='C', LC_CTYPE='UTF-8').isascii()

        # Seasonal Christmas mode: auto-on in December live, auto-off in January, exact width & ASCII safe.
        saved_month = os.environ.get('SQUAD_THEME_MONTH')
        try:
            os.environ['SQUAD_THEME_MONTH'] = '12'
            assert tui.resolve_christmas('auto', live=True) is True
            assert tui.resolve_christmas('auto', live=False) is False
            assert tui.resolve_christmas('off', live=True) is False
            os.environ['SQUAD_THEME_MONTH'] = '01'
            assert tui.resolve_christmas('auto', live=True) is False
            assert tui.resolve_christmas('christmas', live=False) is True
        finally:
            if saved_month is None:
                os.environ.pop('SQUAD_THEME_MONTH', None)
            else:
                os.environ['SQUAD_THEME_MONTH'] = saved_month
        try:
            for ascii_mode in (False, True):
                tui.ASCII = ascii_mode
                for layout in ('classic', 'dash'):
                    for width in (20, 34, 45, 80, 120):
                        f0 = tui.render_snapshot(dash_state, width, str(db), layout=layout, christmas=True, frame=0)
                        f6 = tui.render_snapshot(dash_state, width, str(db), layout=layout, christmas=True, frame=6)
                        assert all(tui.disp_width(line) <= width for line in f0.splitlines()), (ascii_mode, layout, width)
                        assert not ascii_mode or f0.isascii(), (layout, width)
                        if width >= 34:
                            assert f0 != f6, (ascii_mode, layout, width)
                            if not ascii_mode:
                                assert '🎄' in f0 and '🎅' in f0 and '🦌' in f0
                            else:
                                assert '/^\\' in f0 and ':D' in f0
        finally:
            tui.ASCII = False
    print('squad TUI smoke: OK')


if __name__ == '__main__':
    main()
