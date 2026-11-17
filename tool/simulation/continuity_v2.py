"""Bounded streaming/lifecycle probe; never infer success from missing evidence."""
from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import shutil
import subprocess
import time
import uuid

from continuity_probe import ContinuityDevice, matches, summarize_episode
from device_io import push
from process_batch import PACKAGE, write_json
from verify_build import verify

PROTOCOL=Path(__file__).with_name('continuity_protocol_v2.json')
REPO=Path(__file__).resolve().parents[2]
SOURCES=['lib/simulation/simulation_bundle.dart','lib/simulation/simulation_frame_stream.dart',
         'lib/simulation/simulation_session.dart','lib/simulation/simulation_episode.dart',
         'lib/simulation_main.dart','lib/camera_screen.dart','tool/simulation/continuity_v2.py',
         'tool/simulation/continuity_probe.py','tool/simulation/device_io.py','tool/simulation/process_batch.py',
         'tool/simulation/verify_build.py']


def sha(raw): return hashlib.sha256(raw).hexdigest()
def load(path): return json.loads(Path(path).read_bytes())
def digest(path): return sha(Path(path).read_bytes())


def process_id(device):
    result=subprocess.run(device.base+['shell','pidof',PACKAGE],capture_output=True,timeout=15)
    if result.returncode==1: return None  # am start may return before zygote forks.
    if result.returncode: raise subprocess.CalledProcessError(result.returncode,result.args)
    return result.stdout.decode().strip() or None


def validate(p):
    if p['schemaVersion']!=2 or p['promotionAllowed'] is not False:
        raise ValueError('Research-only v2 protocol required')
    for key,minimum,maximum in [('durationSeconds',5,300),('fps',1,15),('reopenCycles',1,5),('reopenSeconds',2,10),('controllerDeadlineSeconds',30,900)]:
        if type(p[key]) is not int or not minimum<=p[key]<=maximum: raise ValueError('Invalid '+key)
    if not p['sourceSequenceIds'] or len(set(p['sourceSequenceIds']))!=len(p['sourceSequenceIds']):
        raise ValueError('Distinct source sequences required')
    if type(p.get('previewEveryFrames',1)) is not int or not 1<=p.get('previewEveryFrames',1)<=15:
        raise ValueError('Invalid preview cadence')
    if ('maximumInputLagSeconds' in p and (type(p['maximumInputLagSeconds']) is not int or not 1<=p['maximumInputLagSeconds']<=30)):
        raise ValueError('Invalid input completion lag')
    previous=-1
    for cycle in p['backgroundCycles']:
        at,seconds=cycle['afterSeconds'],cycle['seconds']
        if (type(at) is not int or type(seconds) is not int or at<=previous or
                not 1<=seconds<=10 or not 1<=at or at+seconds>=p['durationSeconds']):
            raise ValueError('Invalid lifecycle cycle')
        previous=at+seconds
    if not p['backgroundCycles']: raise ValueError('Actual lifecycle action required')
    if p['controllerDeadlineSeconds'] <= p['durationSeconds']+p['reopenCycles']*(p['reopenSeconds']+3):
        raise ValueError('Controller deadline cannot cover declared inputs')


def package(source,target,protocol_path=PROTOCOL):
    source,target=Path(source),Path(target)
    raw=Path(protocol_path).read_bytes();p=json.loads(raw);validate(p)
    original=load(source/'runtime/manifest.json')
    if original.get('synthetic') is not True or original.get('promotionAllowed') is not False:
        raise ValueError('Synthetic non-promoted source required')
    by_id={s['id']:s for s in original['sequences']}
    if len(by_id)!=len(original['sequences']) or not set(p['sourceSequenceIds'])<=set(by_id):
        raise ValueError('Missing/duplicate source')
    target.mkdir(parents=True,exist_ok=False);runtime=target/'runtime';runtime.mkdir()
    copied=set();sequences=[]
    plans=[('long',p['durationSeconds'],p['sourceSequenceIds'][0])]+[
        (f'reopen-{i+1}',p['reopenSeconds'],p['sourceSequenceIds'][(i+1)%len(p['sourceSequenceIds'])])
        for i in range(p['reopenCycles'])]
    for name,seconds,identifier in plans:
        s=by_id[identifier]
        if not s['frames'] or not s['sensors']: raise ValueError('Empty source input')
        # Validate and copy each physical asset once, independent of duration.
        for frame in s['frames']:
            for kind in ('yuv','preview'):
                a=frame[kind];relative=a['path'];path=(source/'runtime'/relative).resolve()
                if not path.is_relative_to((source/'runtime').resolve()) or digest(path)!=a['sha256']:
                    raise ValueError('Changed/escaped source asset')
                if relative not in copied:
                    destination=runtime/relative;destination.parent.mkdir(parents=True,exist_ok=True)
                    shutil.copyfile(path,destination);copied.add(relative)
        frames=[{**s['frames'][i%len(s['frames'])], 'frameId':i+1,'offsetUs':round(i*1e6/p['fps']),
                 'deliveryDelayUs':0,'drop':False} for i in range(seconds*p['fps']+1)]
        sensors=[{**s['sensors'][i%len(s['sensors'])],'offsetUs':round(i*1e6/60)} for i in range(seconds*60+1)]
        sequences.append({**s,'id':f'continuity-v2-{name}','streamAssets':True,
                          'previewEveryFrames':p.get('previewEveryFrames',1),'frames':frames,'sensors':sensors})
    write_json(runtime/'manifest.json',{'schemaVersion':1,'synthetic':True,'promotionAllowed':False,
        'corpusId':p['experimentId'],'scope':p['scope'],'sequences':sequences})
    (target/'protocol.json').write_bytes(raw)
    frozen={}
    for relative in SOURCES:
        content=(REPO/relative).read_bytes();frozen[relative]=sha(content)
        destination=target/'frozen'/relative;destination.parent.mkdir(parents=True,exist_ok=True);destination.write_bytes(content)
    write_json(target/'provenance.json',{'schemaVersion':2,'promotionAllowed':False,
        'runtimeManifestSha256':digest(runtime/'manifest.json'),'protocolSha256':sha(raw),
        'sourceManifestSha256':digest(source/'runtime/manifest.json'),'sourceSequenceIds':p['sourceSequenceIds'],
        'repeatedSourcePixels':True,'calibratedSensorModel':False,'frozenSources':frozen})
    print(f'CONTINUITY_V2_PACKAGE {len(sequences)} episodes, {sum(len(s["frames"]) for s in sequences)} frames',flush=True)


def validate_identity(root,live=False):
    p=load(root/'protocol.json');validate(p)
    provenance=load(root/'provenance.json');m=load(root/'runtime/manifest.json')
    if (provenance['promotionAllowed'] is not False or m['promotionAllowed'] is not False or
            provenance['runtimeManifestSha256']!=digest(root/'runtime/manifest.json') or
            provenance['protocolSha256']!=digest(root/'protocol.json') or
            set(provenance['frozenSources'])!=set(SOURCES)):
        raise ValueError('Foreign input identity')
    for path,expected in provenance['frozenSources'].items():
        if digest(root/'frozen'/path)!=expected or (live and digest(REPO/path)!=expected):
            raise ValueError('Changed frozen/live source: '+path)
    return p,m,provenance


def summarize(sequence,receipt,disposal,cycles,maximum_input_lag_seconds=15):
    row=summarize_episode(sequence,receipt,disposal,resumed_expected=bool(cycles))
    events=receipt['events'];diagnostics=receipt.get('diagnostics',{})
    states=[e for e in events if e['type']=='lifecycle_state']
    observed=[];paused=None
    for e in states:
        if e['state']=='paused': paused=e['elapsedUs']
        if e['state']=='resumed' and paused is not None:
            observed.append({'pauseUs':paused,'resumeUs':e['elapsedUs'],'durationUs':e['elapsedUs']-paused,
                'postResumeDelivery':any(f['type']=='frame_delivered' and f['elapsedUs']>=e['elapsedUs'] for f in events)})
            paused=None
    acceptance=[e for e in events if e['type']=='perception_acceptance']
    invalid=[e for e in acceptance if e['accepted'] and
             (e['ageAtCheckStartUs']<0 or e['ageAtCheckStartUs']>e['maximumAgeUs'] or e['reason'] is not None)]
    stream=diagnostics.get('stream',{});end=(disposal or {}).get('stream',{})
    preview_count=math.ceil(len(sequence['frames'])/sequence.get('previewEveryFrames',1))
    reads_verified=(stream.get('completedAssetReads')==len(sequence['frames'])+preview_count and
                    stream.get('completedPreviewReads')==preview_count)
    input_ended=[e for e in events if e['type']=='input_ended']
    lag=(input_ended[0]['elapsedUs']-sequence['frames'][-1].get('offsetUs',0)) if len(input_ended)==1 else None
    timing_pass=(maximum_input_lag_seconds is None or lag is not None and 0<=lag<=maximum_input_lag_seconds*1000000)
    errors=[e for e in events if e['type'] in ('asset_error','startup_error','callback_error','progress_error','episode_error')]
    exact_lifecycle=(len(observed)==len(cycles) and all(c['postResumeDelivery'] and
                     c['durationUs'] >= expected['seconds']*1000000*.8 for c,expected in zip(observed,cycles))) if cycles else True
    samples=[e for e in events if e['type']=='resource_sample']
    row.update({'stream':stream,'streamAtDisposal':end,'lifecycleCycles':observed,
        'allLifecycleCyclesObserved':exact_lifecycle,'errors':errors,
        'acceptanceEvidence':{'samples':len(acceptance),'accepted':sum(e['accepted'] for e in acceptance),
            'rejectedReasons':dict(Counter(e['reason'] for e in acceptance if not e['accepted'])),
            'invalidAcceptedResults':invalid,'scope':'Existing scheduler gate only; depth and spatial gates are separate'},
        'resourceTrend':[{'elapsedUs':e['elapsedUs'],'rssBytes':e['currentRssBytes'],
                          'depthWorkerOwnedInputs':e.get('scheduler',{}).get('depthWorkerOwnedInputs')} for e in samples],
        'expectedVerifiedModelReads':len(sequence['frames']),'expectedVerifiedPreviewReads':preview_count,
        'readCountsMatch':reads_verified,
        'inputCompletionLagUs':lag,'maximumInputLagSeconds':maximum_input_lag_seconds,
        'inputTimingPassed':timing_pass,
        'bufferChecksPassed':bool(stream and reads_verified and stream['peakBufferedBytes']<=8*1024*1024 and stream['peakBufferedFrames']<=3 and
                                  end.get('bufferedBytes')==0 and end.get('pendingAssetReads')==0 and end.get('disposed') is True),
        'callbacksDrained':bool(disposal and disposal.get('activeFrameCallbacks')==0),
        'eventRetentionComplete':diagnostics.get('omittedEvents')==0,
        'nativeQueueScope':'Dart depth owner active/pending sampled; native internal queues uninstrumented'})
    row['checksPassed']=bool(row['completedInput'] and row['exactDeliveredIds'] and row['liveModels'] and
        row['disposalObserved'] and row['allLifecycleCyclesObserved'] and row['bufferChecksPassed'] and
        row['callbacksDrained'] and row['eventRetentionComplete'] and timing_pass and not errors and not invalid)
    return row


def evaluate(root):
    root=Path(root);p,m,provenance=validate_identity(root)
    control=load(root/'runtime/control.json');run_id=control['runId'];identity=provenance['runtimeManifestSha256']
    output=root/'app-reports';controller=load(output/'controller.json')
    if not matches(controller,run_id,identity): raise ValueError('Foreign controller')
    rows=[]
    for index,s in enumerate(m['sequences']):
        name=f'run-{s["id"]}.json'
        if not (output/name).exists(): continue
        receipt=load(output/name)
        disposal=load(output/(name+'.disposal.json')) if (output/(name+'.disposal.json')).exists() else None
        if not matches(receipt,run_id,identity,s['id']) or (disposal and not matches(disposal,run_id,identity,s['id'])):
            raise ValueError('Foreign episode receipt')
        rows.append(summarize(s,receipt,disposal,p['backgroundCycles'] if index==0 else [],p.get('maximumInputLagSeconds')))
    terminal=load(output/'batch-complete.json') if (output/'batch-complete.json').exists() else None
    framework=load(output/'framework-errors.json') if (output/'framework-errors.json').exists() else None
    if framework and not matches(framework,run_id,identity): raise ValueError('Foreign framework errors')
    complete=bool(matches(terminal,run_id,identity) and terminal.get('completed') is True and len(rows)==len(m['sequences']))
    errors=framework.get('errors',[]) if framework else []
    expected_actions=[(i,action) for i in range(len(p['backgroundCycles'])) for action in ('home','resume')]
    actual_actions=[(a.get('cycle'),a.get('action')) for a in controller['actions']]
    process_ids={s['pid'] for s in controller.get('processIds',[]) if s['pid']}
    stable_process=bool(controller.get('processIds') and len(process_ids)==1 and
                        all(s['pid'] in process_ids and ' ' not in s['pid'] for s in controller['processIds']))
    passed=bool(complete and all(r['checksPassed'] for r in rows) and not controller['timedOut'] and
                not controller['anrObserved'] and not controller['transportErrors'] and not controller.get('error') and not errors and
                actual_actions==expected_actions and stable_process and framework is not None)
    result={'schemaVersion':2,'promotionAllowed':False,'runId':run_id,'manifestSha256':identity,
        'completedBatch':complete,'softwareProbeChecksPassed':passed,'episodes':rows,'controller':controller,
        'frameworkErrors':errors,'physicalDeviceValidation':'not_run','controlledWalking':'not_run',
        'nativeInferenceQueueMeasured':False,'phoneThermalValidation':'not_run','scope':p['scope']}
    result['oneObservedProcess']=stable_process
    target=root/'continuity-v2-evaluation.json'
    if target.exists():raise FileExistsError('Preserve original evaluation')
    write_json(target,result)
    print(json.dumps({'runId':run_id,'completedBatch':complete,'softwareProbeChecksPassed':passed,
        'episodes':[{'id':r['sequenceId'],'frames':r['deliveredFrames'],'passed':r['checksPassed']} for r in rows]},indent=2),flush=True)
    return result


def run(root,adb,serial,build_receipt):
    root=Path(root).resolve();p,m,provenance=validate_identity(root,live=True)
    if not serial.startswith('emulator-'):raise ValueError('Emulator-only probe')
    device=ContinuityDevice(adb,serial)
    if device.call('shell','getprop','ro.kernel.qemu').stdout.strip()!=b'1':raise ValueError('Not an emulator')
    output=root/'app-reports';output.mkdir(exist_ok=False)
    verify(Path(build_receipt),adb,serial)
    shutil.copyfile(build_receipt,output/'build-receipt.json')
    shutil.copyfile(Path(build_receipt).with_name('installed-build-verification.json'),output/'installed-build-verification.json')
    run_id=str(uuid.uuid4());identity=provenance['runtimeManifestSha256']
    write_json(root/'runtime/control.json',{'sequenceId':'all','autoClose':True,'runId':run_id})
    controller={'schemaVersion':2,'promotionAllowed':False,'runId':run_id,'manifestSha256':identity,
        'actions':[],'transportErrors':[],'timedOut':True,'anrObserved':False,'error':None,'resourceSnapshots':[],'processIds':[]}
    start=time.monotonic();ready=False;cycle_index=0;home_at=None;next_resource=0
    first=m['sequences'][0]['id'];collected=set()
    try:
        device.stop();push(adb,serial,root/'runtime');device.call('logcat','-c');device.start()
        while time.monotonic()-start<p['controllerDeadlineSeconds']:
            progress=device.read_json(f'run-{first}.json.progress.json')
            if matches(progress,run_id,identity,first):
                if not ready:
                    first_pid=process_id(device)
                    if not first_pid: raise RuntimeError('Process missing at first matching playback progress')
                    controller['processIds'].append({'elapsedSeconds':time.monotonic()-start,'pid':first_pid})
                ready=True
                elapsed=progress.get('elapsedUs',0)/1e6
                if cycle_index<len(p['backgroundCycles']):
                    cycle=p['backgroundCycles'][cycle_index]
                    if home_at is None and elapsed>=cycle['afterSeconds']:
                        device.call('shell','input','keyevent','KEYCODE_HOME');home_at=time.monotonic()
                        controller['actions'].append({'action':'home','cycle':cycle_index,'elapsedSeconds':home_at-start,'progressUs':progress['elapsedUs']})
                    elif home_at is not None and time.monotonic()-home_at>=cycle['seconds']:
                        device.start()
                        controller['actions'].append({'action':'resume','cycle':cycle_index,'elapsedSeconds':time.monotonic()-start})
                        home_at=None;cycle_index+=1
            batch=device.read_json('batch-progress.json')
            if matches(batch,run_id,identity):
                (output/'batch-progress.json').write_text(json.dumps(batch),encoding='utf-8')
            # Only read a large episode receipt when disposal is likely complete.
            for s in m['sequences']:
                identifier=s['id']
                if identifier in collected:continue
                disposal=device.read_json(f'run-{identifier}.json.disposal.json')
                if matches(disposal,run_id,identity,identifier):
                    receipt=device.read_json(f'run-{identifier}.json')
                    if matches(receipt,run_id,identity,identifier):
                        write_json(output/f'run-{identifier}.json',receipt)
                        write_json(output/f'run-{identifier}.json.disposal.json',disposal);collected.add(identifier)
                        print(f'CONTINUITY_V2_COLLECT {len(collected)}/{len(m["sequences"])} {identifier}',flush=True)
            now=time.monotonic()-start
            if now>=next_resource:
                next_resource=now+30
                controller['anrObserved'] |= device.has_anr()
                observed_pid=process_id(device)
                if observed_pid:
                    controller['processIds'].append({'elapsedSeconds':now,'pid':observed_pid})
                elif ready:
                    raise RuntimeError('Application process missing after playback started')
                status={'elapsedSeconds':now,'ready':ready,'collectedEpisodes':len(collected),
                        'progressUs':progress.get('elapsedUs') if matches(progress,run_id,identity,first) else None}
                print('CONTINUITY_V2_PROGRESS '+json.dumps(status),flush=True)
                for service in ('thermalservice','meminfo '+PACKAGE):
                    args=service.split()
                    try:
                        data=device.call('shell','dumpsys',*args).stdout.decode(errors='replace')
                    except subprocess.SubprocessError as error:data='unavailable: '+str(error)
                    filename=f'{args[0]}-{len(controller["resourceSnapshots"]):03}.txt'
                    (output/filename).write_text(data,encoding='utf-8')
                    controller['resourceSnapshots'].append({'elapsedSeconds':now,'file':filename,'scope':'emulator OS diagnostic, not calibrated phone thermal'})
            terminal=device.read_json('batch-complete.json')
            if matches(terminal,run_id,identity):
                write_json(output/'batch-complete.json',terminal)
                if len(collected)==len(m['sequences']) or terminal.get('completed') is False:
                    controller['timedOut']=False;break
            controller['transportErrors']=device.transport_errors
            write_json(output/'controller-progress.json',controller)
            time.sleep(1)
    except Exception as error:
        controller['timedOut']=False  # An explicit error is distinct from deadline expiry.
        controller['error']=repr(error)
    finally:
        controller['transportErrors']=device.transport_errors
        for s in m['sequences']:
            for suffix in ('','.disposal.json','.progress.json'):
                name=f'run-{s["id"]}.json{suffix}'
                value=device.read_json(name)
                if matches(value,run_id,identity,s['id']):write_json(output/name,value)
        framework=device.read_json('framework-errors.json')
        if matches(framework,run_id,identity):write_json(output/'framework-errors.json',framework)
        if ready:
            try:
                final_pid=process_id(device)
                if final_pid: controller['processIds'].append({'elapsedSeconds':time.monotonic()-start,'pid':final_pid})
                else: controller['error']=controller['error'] or 'Process missing at final collection'
            except subprocess.SubprocessError as error:
                controller['error']=controller['error'] or repr(error)
        write_json(output/'controller.json',controller)
        try:(output/'logcat.txt').write_text(device.diagnostics(),encoding='utf-8')
        finally:device.stop()
    return evaluate(root)


def seal(root):
    root=Path(root);validate_identity(root)
    evaluation=load(root/'continuity-v2-evaluation.json')
    if evaluation['manifestSha256']!=digest(root/'runtime/manifest.json'):raise ValueError('Foreign evaluation')
    target=root/'seal.json'
    if target.exists():raise FileExistsError('Preserve seal')
    files={p.relative_to(root).as_posix():digest(p) for p in sorted(root.rglob('*')) if p.is_file()}
    write_json(target,{'schemaVersion':2,'promotionAllowed':False,'softwareProbeChecksPassed':evaluation['softwareProbeChecksPassed'],'files':files})
    print(f'CONTINUITY_V2_SEAL {len(files)} files',flush=True)


if __name__=='__main__':
    parser=argparse.ArgumentParser();sub=parser.add_subparsers(dest='action',required=True)
    q=sub.add_parser('package');q.add_argument('source',type=Path);q.add_argument('target',type=Path);q.add_argument('--protocol',type=Path,default=PROTOCOL)
    q=sub.add_parser('run');q.add_argument('root',type=Path);q.add_argument('--adb',type=Path,required=True);q.add_argument('--serial',default='emulator-5554');q.add_argument('--build-receipt',type=Path,required=True)
    for action in ('evaluate','seal'):sub.add_parser(action).add_argument('root',type=Path)
    args=parser.parse_args()
    if args.action=='package':package(args.source,args.target,args.protocol)
    elif args.action=='seal':seal(args.root)
    elif args.action=='evaluate':evaluate(args.root)
    else:
        result=run(args.root,args.adb,args.serial,args.build_receipt)
        if not result['softwareProbeChecksPassed']:raise SystemExit(2)
