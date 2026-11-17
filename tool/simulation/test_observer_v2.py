import copy
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import numpy as np

from build_observer_v2_corpus import PROTOCOL, REPO, FAMILIES, build, chart, transform, validate
from summarize_observer_v2 import checked, seal, summarize


class ObserverV2UnitTest(unittest.TestCase):
    def test_disjoint_protocol_and_parameters(self):
        p=json.loads(PROTOCOL.read_bytes()); validate(p)
        for mutation in ('reuse','overlap','family','duplicate','phase','noise','pair'):
            q=copy.deepcopy(p)
            if mutation=='reuse': q['splits']['development']['seeds']=[271010]
            if mutation=='overlap': q['splits']['holdout']['seeds']=q['splits']['development']['seeds']
            if mutation=='family': q['splits']['holdout']['families']=['sparse-arcs']
            if mutation=='duplicate': q['conditions'].append(q['conditions'][0])
            if mutation=='phase': q['phaseOffsets']=[0,0]
            if mutation=='noise': q['conditions'][0]['noise']='invented'
            if mutation=='pair': q['conditions'][1]['pairedWith']='absent'
            with self.subTest(mutation=mutation),self.assertRaises(ValueError): validate(q)

    def test_families_actually_use_seeds_and_transforms_are_deterministic(self):
        for family in set.union(*FAMILIES.values()):
            a=chart(family,1993,64,96,1)
            self.assertEqual(a.tobytes(),chart(family,1993,64,96,1).tobytes())
            self.assertNotEqual(a.tobytes(),chart(family,1994,64,96,1).tobytes())
        image=chart('rotated-solid-panels',1993,64,96,1)
        original=image.tobytes()
        outputs=[]
        for condition in json.loads(PROTOCOL.read_bytes())['conditions']:
            a=transform(image,condition,45)
            np.testing.assert_array_equal(a,transform(image,condition,45))
            outputs.append(a.tobytes())
        self.assertEqual(len(outputs),len(set(outputs)))
        self.assertEqual(original,image.tobytes())


class ObserverV2PipelineTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp=tempfile.TemporaryDirectory()
        cls.root=Path(cls.temp.name)
        p=json.loads(PROTOCOL.read_bytes())
        p['sizes']=[[64,96]]; p['contrasts']=[1]
        p['splits']={'development':{'families':['sparse-cubic-strokes'],'seeds':[1993]},
                     'holdout':{'families':['sparse-sine-strokes'],'seeds':[1994]}}
        p['phaseCells']=[8]; p['phaseOffsets']=[0]
        cls.protocol=cls.root/'protocol.json'
        cls.protocol.write_text(json.dumps(p),encoding='utf-8')
        cls.dart=shutil.which('dart')
        if not cls.dart: raise RuntimeError('Dart required for real pipeline verification')
        build(cls.root/'dev','development',cls.protocol)
        cls.run_dart(cls.root/'dev')
        summarize(cls.root/'dev')
        build(cls.root/'holdout','holdout',cls.protocol,cls.root/'dev')
        cls.run_dart(cls.root/'holdout')

    @classmethod
    def run_dart(cls,root,success=True):
        result=subprocess.run([cls.dart,'run','tool/simulation/quality_observer_v2_benchmark.dart',str(root)],
                              cwd=REPO,capture_output=True,text=True,timeout=60)
        if success and result.returncode: raise AssertionError(result.stdout+result.stderr)
        if not success and result.returncode==0: raise AssertionError('Expected scoring rejection')

    @classmethod
    def tearDownClass(cls): cls.temp.cleanup()

    def test_complete_matrix_comparison_and_no_overwrite(self):
        m,r,p=checked(self.root/'holdout')
        self.assertEqual(len(r['images']),29)
        self.assertEqual(len(m['images']),29)
        output=self.root/'summary-copy'
        shutil.copytree(self.root/'holdout',output)
        summary=summarize(output)
        self.assertEqual(summary['physicalDeviceValidation'],'not_run')
        self.assertFalse(summary['promotionAllowed'])
        self.assertEqual(len(summary['pairs']),8)
        receipt=seal(output)
        self.assertIn('report.md',receipt['files'])
        with self.assertRaises(FileExistsError): seal(output)
        with self.assertRaises(FileExistsError): summarize(output)
        with self.assertRaises(FileExistsError): build(self.root/'dev','development',self.protocol)
        self.run_dart(self.root/'holdout',success=False)

    def test_holdout_needs_completed_identical_development_freeze(self):
        with self.assertRaises(ValueError): build(self.root/'no-dev','holdout',self.protocol)
        p=json.loads(self.protocol.read_bytes()); p['contrasts']=[.5]
        changed=self.root/'changed.json'; changed.write_text(json.dumps(p),encoding='utf-8')
        with self.assertRaises(ValueError): build(self.root/'wrong-dev','holdout',changed,self.root/'dev')
        self.assertFalse((self.root/'wrong-dev').exists())

    def test_tampering_missing_unknown_duplicate_nonfinite_and_path_escape_fail(self):
        for mutation in ('pixels','source','protocol','metadata','missing','duplicate','nonfinite','policy','state','partial','path','empty'):
            with self.subTest(mutation=mutation):
                output=self.root/f'tamper-{mutation}'
                shutil.copytree(self.root/'holdout',output)
                r=json.loads((output/'results.json').read_bytes())
                if mutation=='pixels': (output/r['images'][0]['input']['asset']['path']).write_bytes(b'changed')
                elif mutation=='source': (output/'frozen/lib/research/image_quality_observer_v2.dart').write_text('changed')
                elif mutation=='protocol': (output/'protocol.json').write_text('{}')
                elif mutation=='metadata': r['images'][0]['input']['condition']='foreign'
                elif mutation=='missing': r['images'].pop()
                elif mutation=='duplicate': r['images'][1]=copy.deepcopy(r['images'][0])
                elif mutation=='nonfinite': r['images'][0]['v2']['tileVariation']=[float('nan')]
                elif mutation=='policy': r['images'][0]['v2']['promotionAllowed']=True
                elif mutation=='state': r['images'][0]['v2']['evidence']='foreign'
                elif mutation=='partial': (output/'partial-results.jsonl').write_text('')
                elif mutation=='path': r['images'][0]['input']['asset']['path']='../outside.y8'
                elif mutation=='empty': r['images']=[]
                (output/'results.json').write_text(json.dumps(r),encoding='utf-8')
                if mutation != 'partial':
                    (output/'partial-results.jsonl').write_text(''.join(json.dumps(row)+'\n' for row in r['images']),encoding='utf-8')
                with self.assertRaises((ValueError,KeyError)): summarize(output)
                self.assertFalse((output/'summary.json').exists())

    def test_scorer_rejects_changed_source_pixels_protocol_and_unsafe_paths_before_attempt(self):
        for mutation in ('source','pixels','protocol','escape','duplicate'):
            with self.subTest(mutation=mutation):
                output=self.root/f'score-{mutation}'
                shutil.copytree(self.root/'holdout',output)
                for name in ('attempt.json','partial-results.jsonl','results.json'):
                    (output/name).unlink()
                m=json.loads((output/'manifest.json').read_bytes())
                if mutation=='source': (output/'frozen/lib/research/image_quality_observer_v2.dart').write_text('changed')
                elif mutation=='pixels': (output/m['images'][0]['asset']['path']).write_bytes(b'changed')
                elif mutation=='protocol': (output/'protocol.json').write_text('{}')
                elif mutation=='escape': m['images'][0]['asset']['path']='../outside.y8'
                elif mutation=='duplicate': m['images'][1]=copy.deepcopy(m['images'][0])
                (output/'manifest.json').write_text(json.dumps(m),encoding='utf-8')
                self.run_dart(output,success=False)
                self.assertFalse((output/'attempt.json').exists())


if __name__=='__main__': unittest.main()
