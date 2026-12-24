import json
import os
from pathlib import Path
import sys
import tempfile
import subprocess
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import observer_entry as entry
import statusline


class BindingTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        override = patch.object(entry, 'ROOT', self.root)
        override.start()
        self.addCleanup(override.stop)
        statusline.published.clear()

    def test_parallel_slots_and_recovery(self):
        code = """
import sys,time
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import observer_entry as e
e.ROOT = Path(sys.argv[2])
slot = e.allocate('terminal','/dev/demo')
print(slot['slot'] if slot else 0,flush=True)
sys.stdin.readline()
"""
        procs = []
        try:
            for _ in range(17):
                procs.append(subprocess.Popen([sys.executable,'-I','-B','-c',code,str(Path(entry.__file__).parent),str(self.root)],
                                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True))
            slots = [int(p.stdout.readline()) for p in procs]
            self.assertEqual(sorted(slots), list(range(17)))
            self.assertIsNone(entry.allocate('other', '/dev/other'))
            procs[slots.index(7)].communicate('\n', timeout=3)
            self.assertEqual(entry.allocate('other', '/dev/other')['slot'], 7)
        finally:
            for p in procs:
                if p.poll() is None: p.terminate()
                p.communicate(timeout=3)

    def test_lock_contention_preserves_native_argv(self):
        with (self.root / 'codex-slots.lock').open('a') as held, \
             patch.dict(os.environ, {'ITERM_SESSION_ID':'w0:term'}), \
             patch.object(entry,'HOME',self.root), patch.object(entry,'CODEX_HOME',self.root/'.codex'), \
             patch.object(entry.shutil,'which',return_value='/test/codex'), \
             patch.object(sys.stdin,'isatty',return_value=True), patch.object(sys.stdout,'isatty',return_value=True), \
             patch.object(os,'ttyname',return_value='/dev/test'), patch.object(entry,'service_ready',return_value=True), \
             patch.object(sys,'argv',['entry','resume','existing','hello']), patch.object(os,'execv') as run:
            entry.fcntl.flock(held, entry.fcntl.LOCK_EX)
            # Exercise the actual OS lock in a second process; kill the probe on a blocking regression.
            code = "import sys;from pathlib import Path;sys.path.insert(0,sys.argv[1]);import observer_entry as e;e.ROOT=Path(sys.argv[2]);assert e.allocate('T','/dev/test') is None"
            subprocess.run([sys.executable,'-I','-B','-c',code,str(Path(entry.__file__).parent),str(self.root)],timeout=2,check=True)
            with patch.object(entry.fcntl, 'flock', side_effect=BlockingIOError()) as attempt:
                start = time.monotonic()
                entry.main()
                self.assertLess(time.monotonic() - start, 1)
                self.assertTrue(all(c.args[1] & entry.fcntl.LOCK_NB for c in attempt.call_args_list))
            run.assert_called_once_with('/test/codex',['/test/codex','resume','existing','hello'])
            self.assertFalse(list(self.root.glob('codex-slot-*.json')))
        self.assertIsNotNone(entry.allocate('T','/dev/test'))

    def test_startup_timeout_never_replays_prompt(self):
        with patch.dict(os.environ, {'ITERM_SESSION_ID':'w0:term'}), \
             patch.object(entry,'HOME',self.root), patch.object(entry,'CODEX_HOME',self.root/'.codex'), \
             patch.object(entry.shutil,'which',return_value='/test/codex'), \
             patch.object(sys.stdin,'isatty',return_value=True), patch.object(sys.stdout,'isatty',return_value=True), \
             patch.object(sys,'argv',['entry','one question']), patch.object(os,'execv') as run, \
             patch.object(subprocess,'run',side_effect=[subprocess.CompletedProcess([],1,''),
                        subprocess.TimeoutExpired('start',8)]):
            entry.main()
            run.assert_called_once_with('/test/codex',['/test/codex','one question'])

    def test_fallback(self):
        for args in [['exec','task'],['queue','next'],['--remote','unix://'],['--no-daemon'],['review'],['-p','other'],['--version']]:
            self.assertFalse(entry.supported(args))
        self.assertTrue(entry.supported(['resume','--last']))
        self.assertEqual(entry.invocation(['resume','original'],1)[-1], 'original')
        self.assertEqual(entry.invocation(['-C','/tmp','test'],1)[3],'/tmp')
        with patch.dict(os.environ, {'ITERM_SESSION_ID':'w0:term'}), patch.object(entry,'HOME',self.root), \
             patch.object(entry,'CODEX_HOME',self.root/'.codex'),patch.object(entry.shutil,'which',return_value='/test/codex'), \
             patch.object(sys.stdin,'isatty',return_value=True),patch.object(sys.stdout,'isatty',return_value=True), \
             patch.object(sys,'argv',['entry','one question']),patch.object(entry,'service_ready',return_value=False), \
             patch.object(os,'execv') as run:
            entry.main()
            run.assert_called_once_with('/test/codex',['/test/codex','one question'])

    def test_timeout_requires_two_fresh_reads_and_rotates_identity(self):
        entry.allocate('front','/dev/a')
        path = self.root / f'codex-{os.getpid()}.json'
        write = entry.atomic_write
        def tick(t, wall=None, sid='A'):
            clock = t if wall is None else wall
            def timed_write(file, data):
                write(file, data)
                os.utime(file, (clock, clock))
            with patch.object(time, 'monotonic', return_value=t), \
                 patch.object(time, 'time', return_value=clock), \
                 patch.object(entry, 'atomic_write', side_effect=timed_write):
                statusline.publish(1, {'thread': {'id': sid}})
            return entry.read(path)
        self.assertEqual(tick(1)['sessionID'], '')
        original = tick(2)
        self.assertTrue(original['epoch'])
        self.assertEqual(tick(3), original)
        self.assertEqual(tick(4)['epoch'], original['epoch'])
        late = tick(12)
        self.assertEqual((late['sessionID'], late['epoch']), ('', ''))
        self.assertFalse(tick(27)['epoch'])
        fresh = tick(28)
        self.assertEqual(fresh['sessionID'], 'A')
        self.assertNotEqual(fresh['epoch'], original['epoch'])
        self.assertFalse(tick(29, wall=3029)['epoch'])
        self.assertFalse(tick(30, wall=3030, sid='B')['epoch'])
        self.assertEqual(tick(31, wall=3031, sid='B')['sessionID'], 'B')
        self.assertFalse(tick(32, wall=3010, sid='B')['epoch'])

    def test_publisher_change_and_missing_view_need_confirmation(self):
        entry.allocate('front','/dev/a')
        path = self.root / f'codex-{os.getpid()}.json'
        def sample():
            statusline.publish(1, {'thread': {'id': 'A'}})
            return entry.read(path)
        sample()
        confirmed = sample()
        self.assertTrue(confirmed['epoch'])
        entry.atomic_write(path, dict(confirmed, publisher=999))
        self.assertFalse(sample()['epoch'])
        self.assertNotEqual(sample()['epoch'], confirmed['epoch'])
        path.unlink()
        self.assertFalse(sample()['epoch'])
        self.assertEqual(sample()['sessionID'], 'A')

    def test_frontend_profile_is_private_and_not_shared(self):
        with patch.object(entry, 'CODEX_HOME', self.root):
            for slot in (1, 2, 16):
                self.assertTrue(entry.ensure_profile(slot))
                profile = self.root/(entry.profile_name(slot)+'.config.toml')
                self.assertEqual(profile.stat().st_mode & 0o777, 0o600)
                profile.write_text(profile.read_text()+'\n[tui.model_availability_nux]\n"gpt-6.1-sol" = 1\n')
                self.assertTrue(entry.ensure_profile(slot))
                args = entry.invocation(['resume','original'],slot)
                self.assertEqual(args[args.index('--profile')+1],entry.profile_name(slot))
                self.assertEqual(args[-1],'original')
            self.assertFalse((self.root/'config.toml').exists())
            self.assertRaises(ValueError,entry.profile_name,17)

    def test_profile_never_overwrites_unknown_settings_or_links(self):
        with patch.object(entry, 'CODEX_HOME', self.root):
            self.assertTrue(entry.ensure_profile(1))
            profile=self.root/(entry.profile_name(1)+'.config.toml')
            data=profile.read_bytes()
            for content in (data+b'\n[custom]\nkey = "setting"\n', data.replace(b'statusline_1',b'statusline_2'),b''):
                profile.write_bytes(content)
                self.assertFalse(entry.ensure_profile(1))
                self.assertEqual(profile.read_bytes(),content)
            profile.unlink()
            target=self.root/'config.toml'
            target.write_bytes(data)
            profile.symlink_to(target)
            self.assertFalse(entry.ensure_profile(1))
            self.assertEqual(target.read_bytes(),data)

    def test_identity_and_old_callback(self):
        claimed=entry.allocate('front','/dev/a')
        self.assertEqual(claimed['slot'],1)
        path=self.root/f'codex-{os.getpid()}.json'
        def show(sid):
            return statusline.respond('resources/read',{'uri':statusline.URI+'/1',
                 '_meta':{'com.openai/codex-statusline-state':{'thread':{'id':sid}}}})
        show('A')
        show('A')
        original=entry.read(path)
        show('B')
        self.assertFalse(entry.read(path)['epoch'])
        show('B')
        self.assertEqual(entry.read(path)['sessionID'],'B')
        show('A')
        show('A')
        self.assertNotEqual(original['epoch'],entry.read(path)['epoch'])
        path.unlink()
        show('A')
        self.assertTrue(path.exists())
        self.assertFalse(entry.read(path)['epoch'])
        show('A')
        entry.atomic_write(entry.slot_path(1),dict(claimed,instance='another'))
        show('late')
        self.assertEqual(entry.read(path)['sessionID'],'A')
        statusline.published.clear()
        show(None)
        self.assertEqual(entry.read(path)['sessionID'],'')
        with patch.object(entry,'atomic_write',side_effect=OSError()):
            self.assertTrue(show('C')['contents'])
        self.assertEqual(len(statusline.respond('tools/list',{})['tools']),17)
        self.assertTrue(statusline.respond('resources/read',{'uri':statusline.URI})['contents'])

if __name__=='__main__':
    unittest.main()
