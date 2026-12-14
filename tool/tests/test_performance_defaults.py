"""三套宿主互相独立。模板变动需要同时保留行为和平台装配。"""

from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PerformanceDefaults(unittest.TestCase):
    def test_sources_and_generated_template(self):
        starter = ROOT / 'examples/starter_app'
        apps = [starter, ROOT/'apps/koi_admin_app', ROOT/'examples/workbench_app']
        if (ROOT/'blueprint.json').is_file():
            import json
            apps = [ROOT / json.loads((ROOT/'blueprint.json').read_bytes())['app']]
        for app in apps:
            with self.subTest(app=app.name):
                main = (app/'lib/main.dart').read_text()
                self.assertIn('AppPerformance.install()', main)
                self.assertIn('PerformanceRoot(', main)
                if app.name=='koi_admin_app':
                    self.assertIn('PerformanceRoot(', (app/'lib/bootstrap.dart').read_text())
                host=(app/'lib/core/app_performance.dart').read_text()
                for marker in ('FrameSession(recorder)', 'history.attach()', 'history.detach()',
                               'recorder.connect(null)', 'history.drain()', 'KOI_PERFORMANCE_ENABLED'):
                    self.assertIn(marker,host)
                for name in ('history_native.dart','history_web.dart'):
                    self.assertIn(name,host)
                    self.assertTrue((app/'lib/core'/name).is_file())
                for path in ('test/performance_switch_test.dart','test/performance_host_test.dart',
                             'test/performance_history_test.dart','test/browser/performance_history_browser_test.dart'):
                    self.assertTrue((app/path).is_file())
                lines=(app/'pubspec.yaml').read_text().splitlines()
                for dep in ['web','path_provider']:
                    self.assertEqual(sum(s.startswith('  '+dep+':')for s in lines),1)

    def test_shared_engine_stays_independent_of_platform(self):
        for name in ('perf_history.dart','performance.dart'):
            source=(ROOT/'packages/koi_core/lib'/name).read_text()
            for dep in ('dart:io','dart:js_interop','package:flutter/','package:path_provider/','package:web/'):
                self.assertNotIn(dep,source)
