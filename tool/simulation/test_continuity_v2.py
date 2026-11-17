import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace

from continuity_v2 import PROTOCOL, evaluate, package, process_id, sha, summarize, validate, validate_identity


class ContinuityV2Test(unittest.TestCase):
    def test_async_activity_launch_can_precede_process_visibility(self):
        device=SimpleNamespace(base=['adb','-s','emulator-5554'])
        with patch('subprocess.run',side_effect=[SimpleNamespace(returncode=1,stdout=b''),
                                              SimpleNamespace(returncode=0,stdout=b'123\n')]):
            self.assertIsNone(process_id(device))
            self.assertEqual(process_id(device),'123')

    def test_protocol_rejects_incomplete_schedule_and_deadline(self):
        p=json.loads(PROTOCOL.read_bytes());validate(p)
        for mutation in ('long','zero','late','overlap','deadline','promotion'):
            q=copy.deepcopy(p)
            if mutation=='long':q['durationSeconds']=301
            elif mutation=='zero':q['reopenCycles']=0
            elif mutation=='late':q['backgroundCycles'][1]['afterSeconds']=299
            elif mutation=='overlap':q['backgroundCycles'][1]['afterSeconds']=31
            elif mutation=='deadline':q['controllerDeadlineSeconds']=301
            elif mutation=='promotion':q['promotionAllowed']=True
            with self.subTest(mutation=mutation),self.assertRaises(ValueError):validate(q)

    def test_package_streams_long_metadata_copies_unique_assets_and_freezes_sources(self):
        with tempfile.TemporaryDirectory() as folder:
            root=Path(folder);source=root/'source';(source/'runtime').mkdir(parents=True)
            pixels=bytes([40,50,60,70,128,128]);(source/'runtime/pixels').write_bytes(pixels)
            asset={'path':'pixels','sha256':sha(pixels)}
            seq={'id':'one','width':2,'height':2,'rotationDegrees':0,'mirrored':False,
                 'pixelFormat':'i420-bt601-limited','frames':[{'frameId':1,'offsetUs':0,'deliveryDelayUs':0,
                    'drop':False,'yuv':asset,'preview':asset}],
                 'sensors':[{'offsetUs':0,'accelerometer':[0,9,0],'gyroscope':[0,0,0]}]}
            (source/'runtime/manifest.json').write_text(json.dumps({'synthetic':True,'promotionAllowed':False,'sequences':[seq]}))
            p=json.loads(PROTOCOL.read_bytes());p['sourceSequenceIds']=['one']
            protocol=root/'protocol.json';protocol.write_text(json.dumps(p))
            package(source,root/'out',protocol)
            _,m,provenance=validate_identity(root/'out',live=True)
            self.assertEqual(len(m['sequences']),6)
            self.assertEqual(len(m['sequences'][0]['frames']),4501)
            self.assertEqual(m['sequences'][0]['frames'][-1]['offsetUs'],300000000)
            self.assertTrue(all(s['streamAssets'] for s in m['sequences']))
            self.assertEqual(len(list((root/'out/runtime').iterdir())),2)
            self.assertNotIn('annotations',m)
            with self.assertRaises(FileExistsError):package(source,root/'out',protocol)
            (root/'out/protocol.json').write_text('{}')
            with self.assertRaises((ValueError,KeyError)):validate_identity(root/'out')

    def fixture(self):
        seq={'id':'one','frames':[{'frameId':1,'drop':False}]}
        stream={'peakBufferedBytes':100,'peakBufferedFrames':3,'bufferedBytes':100,'pendingAssetReads':0,'disposed':False,
                'completedAssetReads':2,'completedPreviewReads':1}
        diag={'omittedEvents':0,'stream':stream}
        receipt={'completedInput':True,'diagnostics':diag,'events':[
            {'type':'models_loaded','liveYolo':True,'liveDepth':True},
            {'type':'lifecycle_state','state':'paused','elapsedUs':1000000},
            {'type':'lifecycle_state','state':'resumed','elapsedUs':3000000},
            {'type':'frame_delivered','frameId':1,'deliveryAgeUs':100,'elapsedUs':4000000},
            {'type':'input_ended','elapsedUs':5000000},
            {'type':'perception_acceptance','accepted':True,'reason':None,'ageAtCheckStartUs':10,'maximumAgeUs':2000000}]}
        disposal={'routeCompleted':True,'disposed':True,'hostDisposalAcknowledged':True,
                  'activeFrameCallbacks':0,'stream':{**stream,'bufferedBytes':0,'disposed':True}}
        cycles=[{'afterSeconds':1,'seconds':2}]
        return seq,receipt,disposal,cycles

    def test_complete_lifecycle_and_quiescence_are_required(self):
        seq,r,d,c=self.fixture()
        self.assertTrue(summarize(seq,r,d,c)['checksPassed'])
        for mutation in ('missingCycle','shortPause','buffer','read','callback','omitted','host','asset','ids','staleAccepted','lag','missingEnd','badReads'):
            a,b=copy.deepcopy(r),copy.deepcopy(d)
            if mutation=='missingCycle':a['events']=[e for e in a['events'] if e['type']!='lifecycle_state']
            elif mutation=='shortPause':a['events'][2]['elapsedUs']=1100000
            elif mutation=='buffer':b['stream']['bufferedBytes']=100
            elif mutation=='read':b['stream']['pendingAssetReads']=1
            elif mutation=='callback':b['activeFrameCallbacks']=1
            elif mutation=='omitted':a['diagnostics']['omittedEvents']=1
            elif mutation=='host':b['hostDisposalAcknowledged']=False
            elif mutation=='asset':a['events'].append({'type':'asset_error','error':'changed pixels'})
            elif mutation=='ids':a['events'][3]['frameId']=2
            elif mutation=='staleAccepted':a['events'][5]['ageAtCheckStartUs']=2000001
            elif mutation=='lag':a['events'][4]['elapsedUs']=16000000
            elif mutation=='missingEnd':a['events']=[e for e in a['events'] if e['type']!='input_ended']
            elif mutation=='badReads':a['diagnostics']['stream']['completedAssetReads']=0
            with self.subTest(mutation=mutation):self.assertFalse(summarize(seq,a,b,c)['checksPassed'])

    def test_dart_worker_ownership_is_not_claimed_as_native_queue_depth(self):
        seq,r,d,c=self.fixture();row=summarize(seq,r,d,c)
        self.assertIn('uninstrumented',row['nativeQueueScope'])
        self.assertEqual(row['acceptanceEvidence']['accepted'],1)
        self.assertEqual(row['acceptanceEvidence']['invalidAcceptedResults'],[])

    def test_evaluation_requires_matching_framework_process_and_controller_evidence(self):
        with tempfile.TemporaryDirectory() as folder:
            root=Path(folder);source=root/'source';(source/'runtime').mkdir(parents=True)
            pixels=bytes([40,50,60,70,128,128]);(source/'runtime/pixels').write_bytes(pixels)
            asset={'path':'pixels','sha256':sha(pixels)}
            seq={'id':'one','width':2,'height':2,'rotationDegrees':0,'mirrored':False,
                 'pixelFormat':'i420-bt601-limited','frames':[{'frameId':1,'offsetUs':0,'deliveryDelayUs':0,
                    'drop':False,'yuv':asset,'preview':asset}],
                 'sensors':[{'offsetUs':0,'accelerometer':[0,9,0],'gyroscope':[0,0,0]}]}
            (source/'runtime/manifest.json').write_text(json.dumps({'synthetic':True,'promotionAllowed':False,'sequences':[seq]}))
            p=json.loads(PROTOCOL.read_bytes());p.update(sourceSequenceIds=['one'],durationSeconds=5,fps=1,
                reopenCycles=1,reopenSeconds=2,backgroundCycles=[{'afterSeconds':1,'seconds':2}],controllerDeadlineSeconds=30)
            protocol=root/'p.json';protocol.write_text(json.dumps(p))
            package(source,root/'out',protocol);out=root/'out';reports=out/'app-reports';reports.mkdir()
            m=json.loads((out/'runtime/manifest.json').read_bytes())
            identity={'runId':'one-run','manifestSha256':sha((out/'runtime/manifest.json').read_bytes()),'promotionAllowed':False}
            (out/'runtime/control.json').write_text(json.dumps({'runId':'one-run'}))
            for i,s in enumerate(m['sequences']):
                _,r,d,_=self.fixture();r['events']=[e for e in r['events'] if e['type'] not in ('frame_delivered','input_ended') and (i==0 or e['type']!='lifecycle_state')]
                preview_count=(len(s['frames'])+s['previewEveryFrames']-1)//s['previewEveryFrames']
                r['diagnostics']['stream'].update(completedAssetReads=len(s['frames'])+preview_count,completedPreviewReads=preview_count)
                r['events'] += [{'type':'frame_delivered','frameId':f['frameId'],'deliveryAgeUs':100,'elapsedUs':4000000+f['offsetUs']} for f in s['frames']]
                r['events'].append({'type':'input_ended','elapsedUs':4000000+s['frames'][-1]['offsetUs']})
                name=f'run-{s["id"]}.json'
                for filename,value in ((name,r),(name+'.disposal.json',d)):
                    (reports/filename).write_text(json.dumps({**value,**identity,'sequenceId':s['id']}))
            marker={**identity,'completed':True}
            (reports/'batch-complete.json').write_text(json.dumps(marker))
            controller={**identity,'timedOut':False,'anrObserved':False,'transportErrors':[],'error':None,
                        'actions':[{'cycle':0,'action':'home'},{'cycle':0,'action':'resume'}],
                        'processIds':[{'pid':'123'},{'pid':'123'}]}
            (reports/'controller.json').write_text(json.dumps(controller))
            result=evaluate(out)
            self.assertFalse(result['softwareProbeChecksPassed'])
            (out/'continuity-v2-evaluation.json').unlink()
            (reports/'framework-errors.json').write_text(json.dumps({**identity,'errors':[]}))
            result=evaluate(out);self.assertTrue(result['softwareProbeChecksPassed'])
            with self.assertRaises(FileExistsError):evaluate(out)
            (out/'continuity-v2-evaluation.json').unlink()
            controller['processIds'][1]['pid']='124'
            (reports/'controller.json').write_text(json.dumps(controller))
            self.assertFalse(evaluate(out)['softwareProbeChecksPassed'])


if __name__=='__main__':unittest.main()
