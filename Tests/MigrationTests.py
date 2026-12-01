import importlib.util, json, tempfile, unittest, fcntl
from pathlib import Path
spec=importlib.util.spec_from_file_location('migration',Path(__file__).resolve().parents[1]/'Scripts/migrate.py')
module=importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
class MigrationTests(unittest.TestCase):
    def test_preserves_originals_and_mappings(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); old=root/'old';new=root/'new';old.mkdir()
            state={'profiles':[{'id':'fixture-id','name':'Work','desktop':{'appearance':'dark'}}], 'settings':{'parallelDesktops':False}}
            original=json.dumps(state);(old/'state.json').write_text(original)
            (old/'profiles').mkdir();(old/'profiles/fake-login').write_text('fixture-only')
            (old/'signing').mkdir();(old/'signing/private').write_text('not a real key')
            (new/'profiles').mkdir(parents=True)
            self.assertTrue(module.migrate(old,new))
            self.assertEqual((old/'state.json').read_text(),original)
            self.assertEqual((new/'profiles/fake-login').read_text(),'fixture-only')
            self.assertFalse((new/'signing').exists())
            saved=json.loads((new/'state.json').read_text())
            self.assertEqual(saved['profiles'][0]['desktop']['chromeProfile'],'ClaudeSwitcher-fixture-id')
            self.assertFalse(saved['settings']['parallelDesktops'])
            (new/'state.json').write_text('newer user state')
            self.assertFalse(module.migrate(old,new))
            self.assertEqual((new/'state.json').read_text(),'newer user state')
    def test_refuses_active_helper(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);old=root/'old';new=root/'new';(old/'desktops/id').mkdir(parents=True)
            (old/'state.json').write_text('{"profiles":[]}')
            with (old/'desktops/id/desktop.lock').open('w') as lock:
                fcntl.flock(lock.fileno(),fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(RuntimeError):module.migrate(old,new)
            self.assertFalse(new.exists())
if __name__=='__main__':unittest.main()
